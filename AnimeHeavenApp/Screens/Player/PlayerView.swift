import AVFoundation
import CoreVideo
import SwiftUI
import UIKit
import OSLog
import AnimeHeavenCore

private enum DragGestureKind {
    case brightness
    case volume
}

private struct DragHudIndicator: Equatable {
    let kind: DragGestureKind
    let percent: Int
}

struct PlayerView: View {
    let presentation: PlayerPresentation
    let container: AppContainer
    let onDismiss: () -> Void

    @Environment(\.ahPalette) private var palette
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    @StateObject private var modelStorage: ViewModelStorage<PlayerViewModel>
    private var viewModel: PlayerViewModel { modelStorage.value }
    @State private var player: AVQueuePlayer = {
        let queue = AVQueuePlayer()
        queue.actionAtItemEnd = .pause
        queue.automaticallyWaitsToMinimizeStalling = true
        return queue
    }()
    @State private var progress = PlayerProgressModel()
    @State private var pipCoordinator = PipCoordinator()
    @State private var nowPlaying = NowPlayingBridge()

    @State private var isPlaying = false
    @State private var isBuffering = true
    @State private var showBufferingSpinner = false
    @State private var queuedNextEpisodeKey: String?
    @State private var isInPipMode = false
    @State private var hudVisible = true
    @State private var hudNonce = 0
    @State private var isLocked = false
    @State private var showUnlockHint = false
    @State private var isScrubbing = false

    // Scrubbing & seek anti-snapback state
    @State private var pendingSeekTargetMs: Int64?
    @State private var pendingSeekSettleUntil: Date?
    @State private var seekGeneration: UInt64 = 0
    @State private var isSeekInFlight = false
    @State private var debouncedPersistTask: Task<Void, Never>?
    @State private var accumulatedSeekDeltaSec: Int = 0

    // Background / Audio / Stall recovery state
    @State private var wasPlayingBeforeBackground = false
    @State private var backgroundedAt: Date?
    @State private var foregroundPlaybackIntent: Bool?
    #if DEBUG
    @State private var liveTestVideoOutput: AVPlayerItemVideoOutput?
    @State private var liveTestRenderedFrame = false
    @State private var liveTestSawDoubleSpeed = false
    @State private var liveTestEndPositionMs: Int64?
    #endif
    @State private var wasPlayingBeforeAudioInterruption = false
    @State private var stallStartedAt: Date?

    @State private var resizeMode: VideoResizeMode = .fit
    @State private var playbackRate: Float = 1.0
    @State private var isLandscape: Bool
    @State private var seekFeedback: String?
    @State private var seekFeedbackNonce = 0
    @State private var dragIndicator: DragHudIndicator?
    @State private var activeSkipSegment: SkipSegment?
    @State private var handledSkipTypes: Set<SkipSegmentType> = []
    @State private var showUpNextOverlay = false
    @State private var upNextSecondsLeft = 0

    @State private var timeObserverToken: Any?
    @State private var statusObservation: NSKeyValueObservation?
    @State private var timeControlObservation: NSKeyValueObservation?
    @State private var endObserver: NSObjectProtocol?
    @State private var failedEndObserver: NSObjectProtocol?
    @State private var stalledObserver: NSObjectProtocol?
    @State private var audioInterruptionObserver: NSObjectProtocol?
    @State private var audioRouteChangeObserver: NSObjectProtocol?
    @State private var mediaResetObserver: NSObjectProtocol?
    @State private var lastPersistedAtMs: Int64 = 0
    @State private var activeDragKind: DragGestureKind?
    @State private var dragStartBrightness: CGFloat = 0.5
    @State private var dragStartVolume: Float = 0.5
    @State private var isCleanedUp = false
    @State private var hasAudioSession = false
    @State private var brightnessScreen: UIScreen?
    @State private var originalBrightness: CGFloat?
    @State private var unlockHintTask: Task<Void, Never>?
    private static let logger = Logger(subsystem: "me.animeheaven.ios", category: "Playback")

    private let speedOptions: [Float] = [0.75, 1.0, 1.25, 1.5, 2.0]

    private var isLivePlaybackTest: Bool {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("-UITestLivePlayback")
        #else
        false
        #endif
    }

    private var preferredCurrentBufferSeconds: TimeInterval {
        ProcessInfo.processInfo.physicalMemory <= 4 * 1024 * 1024 * 1024 ? 45 : 60
    }

    init(presentation: PlayerPresentation, container: AppContainer, onDismiss: @escaping () -> Void) {
        self.presentation = presentation
        self.container = container
        self.onDismiss = onDismiss
        _isLandscape = State(initialValue: container.settingsStore.autoLandscapePlayer)
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-UITestLivePlayback") {
            _playbackRate = State(initialValue: 2.0)
        }
        #endif
        _modelStorage = StateObject(wrappedValue: ViewModelStorage(PlayerViewModel(
            animeId: presentation.animeId,
            animeTitle: presentation.animeTitle,
            coverUrl: presentation.coverUrl,
            repository: container.repository,
            settingsStore: container.settingsStore,
            skipTimesClient: container.skipTimesClient,
            chunkBooster: container.chunkBooster,
            proxyServer: container.proxyServer,
            networkPolicy: container.networkPolicy,
            preloader: container.preloader
        )))
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            AVPlayerLayerView(
                player: player,
                resizeMode: resizeMode,
                pipCoordinator: pipCoordinator
            )
            .ignoresSafeArea()

            if !isInPipMode {
                gestureOverlay
                    .ignoresSafeArea()
            }

            if !isInPipMode && viewModel.isReconnecting && viewModel.errorMessage == nil {
                HStack(spacing: 10) {
                    ProgressView()
                        .tint(palette.crimson)
                        .scaleEffect(0.95)
                    Text(viewModel.statusBanner ?? "Reconnecting…")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
                .background(Color.black.opacity(0.78), in: Capsule())
                .overlay(Capsule().stroke(Color.white.opacity(0.16), lineWidth: 1))
            } else if !isInPipMode && showBufferingSpinner {
                ProgressView()
                    .tint(palette.crimson)
                    .scaleEffect(1.5)
            }

            if !isInPipMode, let indicator = dragIndicator {
                HStack(spacing: 8) {
                    Image(systemName: indicator.kind == .brightness ? "sun.max.fill" : "speaker.wave.2.fill")
                    Text("\(indicator.percent)%")
                        .monospacedDigit()
                }
                .font(.headline.weight(.bold))
                .foregroundStyle(.white)
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
                .background(Color.black.opacity(0.75), in: Capsule())
            } else if !isInPipMode, let feedback = seekFeedback {
                Text(feedback)
                    .font(.headline.weight(.bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .background(Color.black.opacity(0.75), in: Capsule())
            }

            if !isInPipMode, let err = viewModel.errorMessage {
                VStack(spacing: 14) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.largeTitle)
                        .foregroundStyle(palette.crimson)
                    Text(err)
                        .font(.subheadline)
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 32)
                    HStack(spacing: 12) {
                        Button("Retry") {
                            let resumeMs = progress.positionMs > 0 ? progress.positionMs : nil
                            if viewModel.stream?.episodeKey != nil {
                                viewModel.retryCurrentEpisode(resumeOverrideMs: resumeMs)
                            } else {
                                viewModel.loadEpisode(
                                    episodeKey: presentation.episodeKey,
                                    forceRefreshGate: true,
                                    resumeOverrideMs: resumeMs
                                )
                            }
                        }
                        .padding(.horizontal, 20)
                        .padding(.vertical, 10)
                        .background(palette.crimson, in: Capsule())
                        .foregroundStyle(.white)

                        Button("Close") { exitPlayer() }
                            .padding(.horizontal, 20)
                            .padding(.vertical, 10)
                            .background(Color.white.opacity(0.2), in: Capsule())
                            .foregroundStyle(.white)
                    }
                }
            }

            if !isInPipMode && isLocked && showUnlockHint {
                VStack {
                    HStack {
                        Spacer()
                        Button {
                            isLocked = false
                            showUnlockHint = false
                            hudVisible = true
                            hudNonce += 1
                        } label: {
                            Label("Unlock", systemImage: "lock.open.fill")
                                .font(.subheadline.weight(.bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                .background(Color.black.opacity(0.78), in: Capsule())
                        }
                        .padding(20)
                    }
                    Spacer()
                }
            }

            if !isInPipMode && !isLocked && hudVisible && !showUpNextOverlay && viewModel.errorMessage == nil {
                hudOverlay
                    .transition(.opacity.animation(.easeInOut(duration: 0.18)))
            }

            if !isInPipMode && !isLocked && !hudVisible && !showUpNextOverlay,
               let segment = activeSkipSegment {
                skipPromptOverlay(segment: segment)
            }

            if !isInPipMode && showUpNextOverlay, let nextKey = viewModel.stream?.nextEpisodeKey {
                upNextOverlay(nextEpisodeKey: nextKey)
            }
            #if DEBUG
            if isLivePlaybackTest {
                let phase = liveTestEndPositionMs != nil ? "ended" : (viewModel.errorMessage != nil ? "error" : (isPlaying ? "playing" : "waiting"))
                Text("Live playback status")
                    .font(.system(size: 1))
                    .opacity(0.02)
                    .accessibilityIdentifier("ci.live-playback")
                    .accessibilityValue("phase=\(phase);position=\(liveTestEndPositionMs ?? progress.positionMs);double=\(liveTestSawDoubleSpeed);frame=\(liveTestRenderedFrame);error=\(viewModel.errorMessage ?? "none")")
            }
            #endif
        }
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .onAppear {
            isCleanedUp = false
            updateIdleTimer()
            if isLandscape {
                OrientationManager.shared.lockLandscape()
            }
            configurePlayerObservers()
        }
        .onDisappear {
            cleanupPlayer()
        }
        .task(id: presentation.episodeKey) {
            viewModel.loadEpisode(episodeKey: presentation.episodeKey, resumeOverrideMs: isLivePlaybackTest ? 0 : nil)
        }
        .onChange(of: "\(viewModel.playbackURL?.absoluteString ?? "")|\(viewModel.proxyReloadNonce)", initial: true) { oldKey, newKey in
            guard !isCleanedUp else { return }
            if let newURL = viewModel.playbackURL {
                let forceReload = oldKey.split(separator: "|", omittingEmptySubsequences: false).last
                    != newKey.split(separator: "|", omittingEmptySubsequences: false).last
                if !forceReload,
                   let currentItem = player.currentItem,
                   currentItem.status != .failed,
                   let currentAsset = currentItem.asset as? AVURLAsset,
                   currentAsset.url == newURL {
                    return
                }
                loadIntoAVPlayer(url: newURL)
            } else if !viewModel.isReconnecting {
                player.pause()
                player.removeAllItems()
                queuedNextEpisodeKey = nil
            }
        }
        .onChange(of: viewModel.preparedNextEpisode?.localURL) { _, _ in
            syncQueuedNextItem(viewModel.preparedNextEpisode)
        }
        .onChange(of: isPlaying) { _, _ in
            updateIdleTimer()
        }
        .onChange(of: isBuffering) { _, _ in
            updateIdleTimer()
        }
        .task(id: "\(viewModel.isLoading)|\(isBuffering)|\(viewModel.isDiskCacheWarm)|\(viewModel.errorMessage != nil)|\(viewModel.playbackURL != nil)|\(viewModel.isReconnecting)") {
            let needsSpinner = viewModel.errorMessage == nil && !viewModel.isReconnecting && (viewModel.isLoading || isBuffering)
            if !needsSpinner {
                showBufferingSpinner = false
            } else if viewModel.isDiskCacheWarm || viewModel.playbackURL == nil {
                let delayMs: Int = viewModel.isDiskCacheWarm ? 220 : 180
                try? await Task.sleep(for: .milliseconds(delayMs))
                if !Task.isCancelled && viewModel.errorMessage == nil && !viewModel.isReconnecting && (viewModel.isLoading || isBuffering) {
                    showBufferingSpinner = true
                }
            } else {
                showBufferingSpinner = true
            }
        }
        .onChange(of: isLandscape) { _, landscape in
            if landscape {
                OrientationManager.shared.lockLandscape()
            } else {
                OrientationManager.shared.requestPortrait()
            }
        }
        .onChange(of: scenePhase) { _, phase in
            guard !isCleanedUp else { return }
            switch phase {
            case .background:
                if !isInPipMode {
                    wasPlayingBeforeBackground = isPlaying || player.timeControlStatus == .waitingToPlayAtSpecifiedRate
                    backgroundedAt = Date()
                    persistCurrentProgress()
                    player.pause()
                }
                viewModel.handleBackgroundEntry(isInPip: isInPipMode)
            case .active:
                guard let bgAt = backgroundedAt else { return }
                let elapsed = Date().timeIntervalSince(bgAt)
                backgroundedAt = nil
                let shouldResume = wasPlayingBeforeBackground
                wasPlayingBeforeBackground = false
                // A proxy restart may rebuild the item asynchronously. Preserve a user's
                // paused state until that replacement item becomes ready.
                foregroundPlaybackIntent = shouldResume
                let savedPos = pendingSeekTargetMs ?? progress.positionMs
                Task { @MainActor in
                    let reloaded = await viewModel.handleForegroundReturn(
                        currentPositionMs: savedPos,
                        wasPlaying: shouldResume,
                        elapsedBackgroundSec: elapsed
                    )
                    guard !isCleanedUp else { return }
                    if !reloaded && viewModel.errorMessage == nil {
                        if (player.currentItem == nil || player.currentItem?.status == .failed),
                           let url = viewModel.playbackURL {
                            loadIntoAVPlayer(url: url)
                        } else if shouldResume {
                            foregroundPlaybackIntent = nil
                            ensureAudioSessionActive()
                            if player.currentItem?.status == .readyToPlay {
                                player.playImmediately(atRate: playbackRate)
                            }
                        } else {
                            foregroundPlaybackIntent = nil
                        }
                    }
                }
            default:
                break
            }
        }
        .task(id: "\(hudNonce)|\(isScrubbing)|\(isSeekInFlight)") {
            guard hudVisible && isPlaying && !isScrubbing && !isSeekInFlight else { return }
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled && isPlaying && !isScrubbing && !isSeekInFlight {
                withAnimation { hudVisible = false }
            }
        }
        .task(id: seekFeedbackNonce) {
            guard seekFeedback != nil else { return }
            try? await Task.sleep(for: .milliseconds(900))
            if !Task.isCancelled {
                seekFeedback = nil
                accumulatedSeekDeltaSec = 0
            }
        }
        .task(id: showUpNextOverlay) {
            guard showUpNextOverlay, let nextKey = viewModel.stream?.nextEpisodeKey else { return }
            while upNextSecondsLeft > 0 && !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                if Task.isCancelled { return }
                upNextSecondsLeft -= 1
            }
            if !Task.isCancelled && showUpNextOverlay {
                switchToEpisode(nextKey)
            }
        }
    }

    // MARK: - Gesture Layer

    private var gestureOverlay: some View {
        GeometryReader { geo in
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { location in
                    if isLocked {
                        flashUnlockHint()
                        return
                    }
                    let w = max(1, geo.size.width)
                    let step = viewModel.settingsStore.doubleTapSeekSeconds
                    if location.x < w * 0.38 {
                        seekBy(deltaMs: -Int64(step) * 1000)
                    } else if location.x > w * 0.62 {
                        seekBy(deltaMs: Int64(step) * 1000)
                    } else {
                        togglePlayPause()
                    }
                }
                .onTapGesture(count: 1) {
                    if isLocked {
                        flashUnlockHint()
                    } else {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            hudVisible.toggle()
                        }
                        if hudVisible { hudNonce += 1 }
                    }
                }
                .gesture(
                    DragGesture(minimumDistance: 16)
                        .onChanged { value in
                            guard !isLocked && !isScrubbing else { return }
                            if activeDragKind == nil {
                                // Only engage vertical brightness/volume drag when gesture is predominantly vertical
                                guard abs(value.translation.height) > abs(value.translation.width) else { return }
                                let isLeft = value.startLocation.x < geo.size.width / 2
                                activeDragKind = isLeft ? .brightness : .volume
                                if brightnessScreen == nil {
                                    brightnessScreen = UIApplication.shared.connectedScenes
                                        .compactMap { $0 as? UIWindowScene }
                                        .first { $0.windows.contains(where: \.isKeyWindow) }?.screen
                                    originalBrightness = brightnessScreen?.brightness
                                }
                                dragStartBrightness = brightnessScreen?.brightness ?? 0.5
                                dragStartVolume = player.volume
                            }
                            let delta = -value.translation.height / max(220, geo.size.height * 0.7)
                            switch activeDragKind {
                            case .brightness:
                                let next = min(1.0, max(0.03, dragStartBrightness + delta))
                                brightnessScreen?.brightness = next
                                dragIndicator = DragHudIndicator(kind: .brightness, percent: Int((next * 100).rounded()))
                            case .volume:
                                let next = min(1.0, max(0.0, dragStartVolume + Float(delta)))
                                player.volume = next
                                dragIndicator = DragHudIndicator(kind: .volume, percent: Int((next * 100).rounded()))
                            case nil:
                                break
                            }
                        }
                        .onEnded { _ in
                            activeDragKind = nil
                            dragIndicator = nil
                        }
                )
        }
    }

    // MARK: - HUD Overlay

    private var hudOverlay: some View {
        let isCompactPortrait = !isLandscape && verticalSizeClass == .regular
        return VStack(spacing: 0) {
            // Top bar
            HStack(spacing: isCompactPortrait ? 6 : 8) {
                Button { exitPlayer() } label: {
                    Image(systemName: "chevron.left")
                        .font(.headline.weight(.bold))
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 36)
                        .background(Color.black.opacity(0.55), in: Circle())
                }
                .accessibilityLabel("Close Player")

                VStack(alignment: .leading, spacing: 2) {
                    Text(viewModel.animeTitle)
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    if let epLabel = viewModel.stream?.episodeLabel, !epLabel.isEmpty {
                        Text(epLabel)
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.75))
                            .lineLimit(1)
                    }
                }
                .frame(minWidth: 64, alignment: .leading)
                .layoutPriority(1)

                Spacer(minLength: 4)

                if !isCompactPortrait && viewModel.mirrorState.mirrorCount > 1 {
                    Button {
                        hudNonce += 1
                        viewModel.cycleMirrorManually(currentPositionMs: pendingSeekTargetMs ?? progress.positionMs)
                    } label: {
                        Text(viewModel.mirrorState.displayLabel)
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 6)
                            .background(Color.white.opacity(0.18), in: Capsule())
                            .fixedSize()
                    }
                }

                Button {
                    hudNonce += 1
                    cycleSpeed()
                } label: {
                    Text(String(format: "%.2gx", playbackRate))
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .background(Color.white.opacity(0.18), in: Capsule())
                        .fixedSize()
                }
                .accessibilityLabel("Playback Speed")

                if isCompactPortrait {
                    Menu {
                        Button {
                            hudNonce += 1
                            resizeMode = resizeMode.next()
                        } label: {
                            Label("Aspect: \(resizeMode.rawValue)", systemImage: "aspectratio")
                        }

                        if viewModel.mirrorState.mirrorCount > 1 {
                            Button {
                                hudNonce += 1
                                viewModel.cycleMirrorManually(currentPositionMs: pendingSeekTargetMs ?? progress.positionMs)
                            } label: {
                                Label("Mirror: \(viewModel.mirrorState.displayLabel)", systemImage: "arrow.triangle.2.circlepath")
                            }
                        }

                        if pipCoordinator.isPipSupported {
                            Button {
                                pipCoordinator.startPip()
                            } label: {
                                Label("Picture in Picture", systemImage: "pip.enter")
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(width: 34, height: 34)
                            .background(Color.white.opacity(0.18), in: Circle())
                    }
                    .accessibilityLabel("More Playback Options")
                } else {
                    Button {
                        hudNonce += 1
                        resizeMode = resizeMode.next()
                    } label: {
                        Text(resizeMode.rawValue)
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 6)
                            .background(Color.white.opacity(0.18), in: Capsule())
                            .fixedSize()
                    }
                    .accessibilityLabel("Video Aspect Mode")

                    if pipCoordinator.isPipSupported {
                        Button {
                            pipCoordinator.startPip()
                        } label: {
                            Image(systemName: "pip.enter")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .frame(width: 34, height: 34)
                                .background(Color.white.opacity(0.18), in: Circle())
                        }
                        .accessibilityLabel("Picture in Picture")
                    }
                }

                Button {
                    hudNonce += 1
                    isLandscape.toggle()
                } label: {
                    Image(systemName: "rectangle.portrait.rotate")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                        .background(Color.white.opacity(0.18), in: Circle())
                }
                .accessibilityLabel("Toggle Orientation")

                Button {
                    isLocked = true
                    hudVisible = false
                } label: {
                    Image(systemName: "lock.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                        .background(Color.white.opacity(0.18), in: Circle())
                }
                .accessibilityLabel("Lock Controls")
            }
            .padding(.horizontal, isCompactPortrait ? 12 : 16)
            .padding(.top, 14)
            .padding(.bottom, 16)
            .background(
                LinearGradient(colors: [Color.black.opacity(0.75), .clear], startPoint: .top, endPoint: .bottom)
                    .ignoresSafeArea(edges: [.top, .horizontal])
            )

            Spacer()

            // Center Transport Controls
            HStack(spacing: 36) {
                let step = viewModel.settingsStore.doubleTapSeekSeconds
                Button {
                    seekBy(deltaMs: -Int64(step) * 1000)
                } label: {
                    Image(systemName: "gobackward")
                        .font(.system(size: 28, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 54, height: 54)
                        .background(Color.black.opacity(0.45), in: Circle())
                }
                .accessibilityLabel("Back \(step) seconds")

                Button { togglePlayPause() } label: {
                    Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 34, weight: .bold))
                        .foregroundStyle(.white)
                        .offset(x: isPlaying ? 0 : 2)
                        .frame(width: 72, height: 72)
                        .background(palette.crimson, in: Circle())
                }
                .accessibilityLabel(isPlaying ? "Pause" : "Play")

                Button {
                    seekBy(deltaMs: Int64(step) * 1000)
                } label: {
                    Image(systemName: "goforward")
                        .font(.system(size: 28, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 54, height: 54)
                        .background(Color.black.opacity(0.45), in: Circle())
                }
                .accessibilityLabel("Forward \(step) seconds")
            }

            Spacer()

            // Bottom Episode Nav + Scrubber
            VStack(spacing: 10) {
                HStack(spacing: 8) {
                    if let prevKey = viewModel.stream?.prevEpisodeKey {
                        Button {
                            switchToEpisode(prevKey)
                        } label: {
                            Label("Previous", systemImage: "backward.end.fill")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(Color.white.opacity(0.18), in: Capsule())
                        }
                    }

                    Spacer()

                    if let hudSkipSegment = SkipPromptLogic.hudActiveSegment(
                        positionMs: progress.positionMs,
                        skipTimes: viewModel.skipTimes,
                        skipPromptEnabled: viewModel.settingsStore.skipPromptEnabled
                    ) {
                        Button {
                            executeSkip(segment: hudSkipSegment)
                        } label: {
                            Label(
                                hudSkipSegment.type == .op ? "Skip Opening" : "Skip Ending",
                                systemImage: "forward.fill"
                            )
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(Color.white.opacity(0.18), in: Capsule())
                        }
                    }

                    if let nextKey = viewModel.stream?.nextEpisodeKey {
                        Button {
                            switchToEpisode(nextKey)
                        } label: {
                            Label("Next Ep", systemImage: "forward.end.fill")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(palette.crimson, in: Capsule())
                        }
                    }
                }

                InteractiveSeekBar(
                    progress: progress,
                    accentColor: palette.crimson,
                    onSeekCommitted: { targetMs in
                        seekTo(ms: targetMs, exact: false)
                        hudNonce += 1
                    },
                    onScrubbingChanged: { scrubbing in
                        isScrubbing = scrubbing
                        if !scrubbing { hudNonce += 1 }
                    }
                )
            }
            .padding(.horizontal, 18)
            .padding(.top, 16)
            .padding(.bottom, 16)
            .background(
                LinearGradient(colors: [.clear, Color.black.opacity(0.82)], startPoint: .top, endPoint: .bottom)
                    .ignoresSafeArea(edges: [.bottom, .horizontal])
            )
        }
    }

    @ViewBuilder
    private func skipPromptOverlay(segment: SkipSegment) -> some View {
        VStack {
            Spacer()
            HStack {
                Spacer()
                Button {
                    executeSkip(segment: segment)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "forward.fill")
                        Text(segment.type == .op ? "Skip Opening" : "Skip Ending")
                            .font(.subheadline.weight(.bold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 11)
                    .background(palette.crimson, in: Capsule())
                    .shadow(radius: 8)
                }
                .padding(.trailing, 24)
                .padding(.bottom, 32)
            }
        }
    }

    @ViewBuilder
    private func upNextOverlay(nextEpisodeKey: String) -> some View {
        VStack(spacing: 14) {
            Text("Up Next in \(upNextSecondsLeft)s")
                .font(.headline.weight(.bold))
                .foregroundStyle(.white)
            if let label = viewModel.stream?.nextEpisodeLabel {
                Text(label)
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.8))
            }
            HStack(spacing: 12) {
                Button("Play Now") {
                    switchToEpisode(nextEpisodeKey)
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
                .background(palette.crimson, in: Capsule())
                .foregroundStyle(.white)

                Button("Cancel") {
                    showUpNextOverlay = false
                    hudVisible = true
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
                .background(Color.white.opacity(0.2), in: Capsule())
                .foregroundStyle(.white)
            }
        }
        .padding(24)
        .background(Color.black.opacity(0.85), in: RoundedRectangle(cornerRadius: 16))
    }

    // MARK: - AVPlayer Wiring

    private func loadIntoAVPlayer(url: URL) {
        isBuffering = true
        showUpNextOverlay = false
        activeSkipSegment = nil
        handledSkipTypes.removeAll()
        queuedNextEpisodeKey = nil
        pendingSeekTargetMs = nil
        pendingSeekSettleUntil = nil
        isSeekInFlight = false
        stallStartedAt = nil

        let item = AVPlayerItem(url: url)
        item.preferredForwardBufferDuration = preferredCurrentBufferSeconds
        #if DEBUG
        if isLivePlaybackTest {
            item.forwardPlaybackEndTime = CMTime(seconds: 60, preferredTimescale: 600)
            let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
            ])
            item.add(output)
            liveTestVideoOutput = output
        }
        #endif

        attachItemObservers(to: item, allowResumeSeek: true)

        player.removeAllItems()
        player.insert(item, after: nil)
        syncQueuedNextItem(viewModel.preparedNextEpisode)
    }

    private func attachItemObservers(to item: AVPlayerItem, allowResumeSeek: Bool) {
        statusObservation?.invalidate()
        statusObservation = item.observe(\.status, options: [.new]) { observedItem, _ in
            Task { @MainActor in
                guard !isCleanedUp, player.currentItem === observedItem else { return }
                switch observedItem.status {
                case .readyToPlay:
                    isBuffering = false
                    stallStartedAt = nil
                    let durSec = observedItem.duration.seconds
                    let durMs = durSec.isFinite && durSec > 0 ? Int64(durSec * 1000) : viewModel.initialDurationMs
                    if durMs > 0 { progress.durationMs = durMs }
                    if allowResumeSeek && viewModel.initialResumePositionMs > 0 {
                        let targetMs = viewModel.initialResumePositionMs
                        seekGeneration &+= 1
                        let resumeSeekGeneration = seekGeneration
                        pendingSeekTargetMs = targetMs
                        pendingSeekSettleUntil = Date().addingTimeInterval(2.5)
                        isSeekInFlight = true
                        progress.positionMs = targetMs
                        let target = CMTime(value: targetMs, timescale: 1000)
                        let tol = CMTime(seconds: 0.5, preferredTimescale: 600)
                        await player.seek(to: target, toleranceBefore: tol, toleranceAfter: tol)
                        if resumeSeekGeneration == seekGeneration {
                            isSeekInFlight = false
                            pendingSeekSettleUntil = Date().addingTimeInterval(1.2)
                        }
                    }
                    guard !isCleanedUp, player.currentItem === observedItem else { return }
                    let shouldPlay = foregroundPlaybackIntent ?? true
                    foregroundPlaybackIntent = nil
                    if shouldPlay {
                        ensureAudioSessionActive()
                        player.playImmediately(atRate: playbackRate)
                        viewModel.onPlaybackStarted(durationMs: durMs)
                    }
                case .failed:
                    isBuffering = false
                    stallStartedAt = nil
                    viewModel.onPlaybackError(resumeFromMs: pendingSeekTargetMs ?? progress.positionMs)
                default:
                    break
                }
            }
        }

        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { notification in
            guard let ended = notification.object as? AVPlayerItem else { return }
            Task { @MainActor in
                guard !isCleanedUp, player.currentItem === ended else { return }
                #if DEBUG
                if isLivePlaybackTest {
                    let seconds = ended.currentTime().seconds
                    liveTestEndPositionMs = seconds.isFinite ? Int64(seconds * 1000) : progress.positionMs
                    player.pause()
                    return
                }
                #endif
                let finalDur = progress.durationMs
                viewModel.persistProgress(positionMs: finalDur, durationMs: finalDur, forceWatched: true)
                if viewModel.settingsStore.autoPlayNext && viewModel.stream?.nextEpisodeKey != nil && !isInPipMode {
                    upNextSecondsLeft = 5
                    showUpNextOverlay = true
                    hudVisible = false
                } else {
                    hudVisible = true
                }
            }
        }

        if let failedEndObserver {
            NotificationCenter.default.removeObserver(failedEndObserver)
        }
        let itemId = ObjectIdentifier(item)
        failedEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: item,
            queue: .main
        ) { _ in
            Task { @MainActor in
                guard !isCleanedUp,
                      let current = player.currentItem,
                      ObjectIdentifier(current) == itemId else { return }
                isBuffering = false
                stallStartedAt = nil
                viewModel.onPlaybackError(resumeFromMs: pendingSeekTargetMs ?? progress.positionMs)
            }
        }

        if let stalledObserver {
            NotificationCenter.default.removeObserver(stalledObserver)
        }
        stalledObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemPlaybackStalled,
            object: item,
            queue: .main
        ) { _ in
            Task { @MainActor in
                guard !isCleanedUp,
                      let current = player.currentItem,
                      ObjectIdentifier(current) == itemId else { return }
                if stallStartedAt == nil {
                    stallStartedAt = Date()
                }
                if container.networkPolicy.isInHandoffOrOffline {
                    viewModel.onPlaybackStalled(currentPositionMs: pendingSeekTargetMs ?? progress.positionMs)
                }
            }
        }
    }

    private func syncQueuedNextItem(_ prepared: PreparedNextEpisode?) {
        guard !isCleanedUp else { return }
        let current = player.currentItem
        for item in player.items() where item !== current {
            player.remove(item)
        }
        queuedNextEpisodeKey = nil

        guard let prepared, let current else { return }
        if let currentAsset = current.asset as? AVURLAsset, currentAsset.url == prepared.localURL {
            return
        }
        let nextItem = AVPlayerItem(url: prepared.localURL)
        nextItem.preferredForwardBufferDuration = 15
        if player.canInsert(nextItem, after: current) {
            player.insert(nextItem, after: current)
            queuedNextEpisodeKey = prepared.episodeKey
        }
    }

    private func configurePlayerObservers() {
        guard timeObserverToken == nil else { return }
        pipCoordinator.onPipStateChanged = { active in
            isInPipMode = active
            container.isPlayerInPip = active
            if active { hudVisible = false }
        }

        nowPlaying.bindRemoteCommands(
            skipSeconds: viewModel.settingsStore.doubleTapSeekSeconds,
            onPlay: {
                if !isCleanedUp {
                    ensureAudioSessionActive()
                    player.playImmediately(atRate: playbackRate)
                }
            },
            onPause: { player.pause(); persistCurrentProgress() },
            onToggle: { togglePlayPause() },
            onSeekDelta: { deltaSec in
                let deltaMs = Int64(deltaSec * 1000)
                seekBy(deltaMs: deltaMs)
            }
        )

        audioInterruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { notification in
            let typeRaw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let optionsRaw = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt
            Task { @MainActor in
                guard !isCleanedUp, let typeRaw,
                      let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else { return }
                switch type {
                case .began:
                    wasPlayingBeforeAudioInterruption = isPlaying
                    player.pause()
                    persistCurrentProgress()
                case .ended:
                    let options = AVAudioSession.InterruptionOptions(rawValue: optionsRaw ?? 0)
                    if options.contains(.shouldResume) && wasPlayingBeforeAudioInterruption {
                        wasPlayingBeforeAudioInterruption = false
                        ensureAudioSessionActive()
                        if player.currentItem?.status == .readyToPlay {
                            player.playImmediately(atRate: playbackRate)
                        }
                    } else {
                        wasPlayingBeforeAudioInterruption = false
                    }
                @unknown default:
                    break
                }
            }
        }

        audioRouteChangeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { notification in
            let reasonRaw = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            Task { @MainActor in
                guard !isCleanedUp, let reasonRaw,
                      let reason = AVAudioSession.RouteChangeReason(rawValue: reasonRaw) else { return }
                if reason == .oldDeviceUnavailable {
                    player.pause()
                    persistCurrentProgress()
                    hudVisible = true
                }
            }
        }

        mediaResetObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { _ in
            Task { @MainActor in
                guard !isCleanedUp else { return }
                hasAudioSession = false
                ensureAudioSessionActive()
                if viewModel.playbackURL != nil {
                    viewModel.retryCurrentEpisode(resumeOverrideMs: pendingSeekTargetMs ?? progress.positionMs)
                }
            }
        }

        timeControlObservation = player.observe(\.timeControlStatus, options: [.new]) { p, _ in
            Task { @MainActor in
                guard !isCleanedUp else { return }
                switch p.timeControlStatus {
                case .playing:
                    isPlaying = true
                    isBuffering = false
                    stallStartedAt = nil
                    hudNonce += 1
                case .paused:
                    isPlaying = false
                    stallStartedAt = nil
                case .waitingToPlayAtSpecifiedRate:
                    isBuffering = true
                    if stallStartedAt == nil {
                        stallStartedAt = Date()
                    }
                @unknown default:
                    break
                }
            }
        }

        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        timeObserverToken = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { cmTime in
            Task { @MainActor in
                guard !isCleanedUp, player.currentItem != nil else { return }
                let posSec = cmTime.seconds
                let posMs = posSec.isFinite && posSec >= 0 ? Int64(posSec * 1000) : 0
                #if DEBUG
                if isLivePlaybackTest {
                    if abs(player.rate - 2.0) < 0.01 { liveTestSawDoubleSpeed = true }
                    if let output = liveTestVideoOutput, output.hasNewPixelBuffer(forItemTime: cmTime),
                       output.copyPixelBuffer(forItemTime: cmTime, itemTimeForDisplay: nil) != nil {
                        liveTestRenderedFrame = true
                    }
                }
                #endif

                // Anti-snapback guard: never overwrite user's active drag or unsettled seek target
                if !isScrubbing {
                    if let target = pendingSeekTargetMs {
                        let now = Date()
                        let settleDeadline = pendingSeekSettleUntil ?? .distantPast
                        let arrived = abs(posMs - target) <= 2_500
                        let settled = !isSeekInFlight && (arrived || (!isBuffering && now >= settleDeadline) || now >= settleDeadline.addingTimeInterval(6.0))
                        if settled {
                            pendingSeekTargetMs = nil
                            pendingSeekSettleUntil = nil
                            progress.positionMs = posMs
                        } else {
                            progress.positionMs = target
                        }
                    } else {
                        progress.positionMs = posMs
                    }
                }

                if let item = player.currentItem {
                    let durSec = item.duration.seconds
                    if durSec.isFinite && durSec > 0 {
                        progress.durationMs = Int64(durSec * 1000)
                    }
                    // Select the loadedTimeRange containing currentTime for accurate post-seek buffer display
                    let refSec = Double(progress.positionMs) / 1000.0
                    let ranges = item.loadedTimeRanges.map(\.timeRangeValue)
                    let matchingRange = ranges.first { range in
                        let start = CMTimeGetSeconds(range.start)
                        let end = CMTimeGetSeconds(CMTimeAdd(range.start, range.duration))
                        return start.isFinite && end.isFinite && refSec >= (start - 0.5) && refSec <= (end + 0.5)
                    }
                    if let range = matchingRange {
                        let endSec = CMTimeGetSeconds(CMTimeAdd(range.start, range.duration))
                        if endSec.isFinite && endSec >= 0 {
                            progress.bufferedMs = Int64(endSec * 1000)
                        }
                    } else {
                        progress.bufferedMs = progress.positionMs
                    }
                }

                // 10s continuous-stall watchdog
                if player.timeControlStatus == .waitingToPlayAtSpecifiedRate &&
                    !viewModel.isLoading &&
                    viewModel.errorMessage == nil &&
                    !viewModel.isReconnecting &&
                    !isScrubbing {
                    if let started = stallStartedAt {
                        if Date().timeIntervalSince(started) >= 10.0 {
                            stallStartedAt = nil
                            viewModel.onPlaybackStalled(currentPositionMs: pendingSeekTargetMs ?? progress.positionMs)
                        }
                    } else {
                        stallStartedAt = Date()
                    }
                } else {
                    stallStartedAt = nil
                }

                let effectivePos = pendingSeekTargetMs ?? progress.positionMs
                viewModel.onPlayheadTick(positionMs: effectivePos, durationMs: progress.durationMs)
                if isPlaying && (progress.bufferedMs - effectivePos) >= 15_000 {
                    viewModel.onPlaybackHealthyBufferAhead()
                }
                activeSkipSegment = SkipPromptLogic.resolveActiveSegment(
                    positionMs: effectivePos,
                    durationMs: progress.durationMs,
                    skipTimes: viewModel.skipTimes,
                    skipTimesResolved: viewModel.skipTimesResolved,
                    skipPromptEnabled: viewModel.settingsStore.skipPromptEnabled,
                    fallbackSkipSeconds: viewModel.settingsStore.skipOpSeconds,
                    handledTypes: handledSkipTypes
                )

                nowPlaying.updateMetadata(
                    title: viewModel.animeTitle,
                    episodeLabel: viewModel.stream?.episodeLabel ?? "",
                    positionSec: Double(effectivePos) / 1000.0,
                    durationSec: Double(progress.durationMs) / 1000.0,
                    playbackRate: player.rate
                )

                let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
                if !isScrubbing && !isSeekInFlight && nowMs - lastPersistedAtMs >= 15_000 && progress.durationMs > 0 {
                    lastPersistedAtMs = nowMs
                    viewModel.persistProgress(positionMs: effectivePos, durationMs: progress.durationMs)
                }
            }
        }
    }

    private func togglePlayPause() {
        guard !isCleanedUp, player.currentItem?.status == .readyToPlay else { return }
        if player.timeControlStatus == .playing {
            player.pause()
            persistCurrentProgress()
            hudVisible = true
        } else {
            ensureAudioSessionActive()
            player.playImmediately(atRate: playbackRate)
            hudNonce += 1
        }
    }

    private func seekBy(deltaMs: Int64, label: String? = nil) {
        let base = pendingSeekTargetMs ?? progress.positionMs
        let maxDur = progress.durationMs > 0 ? progress.durationMs : Int64.max
        let target = max(0, min(maxDur, base + deltaMs))

        let deltaSec = Int(deltaMs / 1000)
        if let label {
            accumulatedSeekDeltaSec = 0
            seekFeedback = label
        } else {
            if seekFeedback != nil && ((accumulatedSeekDeltaSec >= 0 && deltaSec >= 0) || (accumulatedSeekDeltaSec <= 0 && deltaSec <= 0)) {
                accumulatedSeekDeltaSec += deltaSec
            } else {
                accumulatedSeekDeltaSec = deltaSec
            }
            seekFeedback = accumulatedSeekDeltaSec >= 0 ? "+\(accumulatedSeekDeltaSec)s" : "\(accumulatedSeekDeltaSec)s"
        }
        seekFeedbackNonce += 1
        seekTo(ms: target, exact: false)
    }

    private func seekTo(ms: Int64, exact: Bool = false) {
        guard !isCleanedUp, player.currentItem != nil else { return }
        let clamped = max(0, progress.durationMs > 0 ? min(progress.durationMs, ms) : ms)
        seekGeneration &+= 1
        let gen = seekGeneration

        pendingSeekTargetMs = clamped
        pendingSeekSettleUntil = Date().addingTimeInterval(2.5)
        progress.positionMs = clamped
        isSeekInFlight = true
        stallStartedAt = nil

        // Wake StreamingChunkBooster immediately for 0 ms target byte prefetch
        viewModel.onPlayheadTick(positionMs: clamped, durationMs: progress.durationMs)

        let cm = CMTime(value: clamped, timescale: 1000)
        let tol: CMTime = exact ? .zero : CMTime(seconds: 0.5, preferredTimescale: 600)
        Task { @MainActor in
            _ = await player.seek(to: cm, toleranceBefore: tol, toleranceAfter: tol)
            guard !isCleanedUp, gen == seekGeneration else { return }
            isSeekInFlight = false
            pendingSeekSettleUntil = Date().addingTimeInterval(1.2)
        }

        // Debounce SQLite persistence & NowPlaying metadata updates so rapid seeks never hitch
        debouncedPersistTask?.cancel()
        debouncedPersistTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, !isCleanedUp else { return }
            let targetPos = pendingSeekTargetMs ?? progress.positionMs
            nowPlaying.updateMetadata(
                title: viewModel.animeTitle,
                episodeLabel: viewModel.stream?.episodeLabel ?? "",
                positionSec: Double(targetPos) / 1000.0,
                durationSec: Double(progress.durationMs) / 1000.0,
                playbackRate: player.rate,
                force: true
            )
            persistCurrentProgress()
        }
    }

    private func executeSkip(segment: SkipSegment) {
        handledSkipTypes.insert(segment.type)
        activeSkipSegment = nil
        let currentPos = pendingSeekTargetMs ?? progress.positionMs
        let action = SkipPromptLogic.resolveSkipAction(
            segment: segment,
            currentPositionMs: currentPos,
            durationMs: progress.durationMs,
            fallbackSkipSeconds: viewModel.settingsStore.skipOpSeconds,
            hasNextEpisode: viewModel.stream?.nextEpisodeKey != nil
        )
        if action.kind == .nextEpisode, let nextKey = viewModel.stream?.nextEpisodeKey {
            viewModel.persistProgress(positionMs: progress.durationMs, durationMs: progress.durationMs, forceWatched: true)
            switchToEpisode(nextKey)
        } else {
            accumulatedSeekDeltaSec = 0
            seekFeedback = action.feedbackLabel
            seekFeedbackNonce += 1
            seekTo(ms: action.targetPositionMs, exact: true)
        }
    }

    private func cycleSpeed() {
        if let idx = speedOptions.firstIndex(of: playbackRate) {
            playbackRate = speedOptions[(idx + 1) % speedOptions.count]
        } else {
            playbackRate = 1.0
        }
        if isPlaying {
            player.rate = playbackRate
        }
    }

    private func switchToEpisode(_ nextEpisodeKey: String) {
        persistCurrentProgress()
        debouncedPersistTask?.cancel()
        debouncedPersistTask = nil
        showUpNextOverlay = false
        activeSkipSegment = nil
        handledSkipTypes.removeAll()
        pendingSeekTargetMs = nil
        pendingSeekSettleUntil = nil
        isSeekInFlight = false
        accumulatedSeekDeltaSec = 0
        stallStartedAt = nil
        progress.positionMs = 0
        progress.durationMs = 0
        progress.bufferedMs = 0

        // Fast 0 ms gapless cut when the next episode is already pre-buffered in AVQueuePlayer
        if queuedNextEpisodeKey == nextEpisodeKey,
           viewModel.preparedNextEpisode?.episodeKey == nextEpisodeKey,
           player.items().count >= 2,
           let promoted = viewModel.promotePreparedNextEpisode() {
            queuedNextEpisodeKey = nil
            player.advanceToNextItem()
            if let nextItem = player.currentItem {
                nextItem.preferredForwardBufferDuration = preferredCurrentBufferSeconds
                attachItemObservers(to: nextItem, allowResumeSeek: false)
                if nextItem.status == .readyToPlay {
                    isBuffering = false
                    let durSec = nextItem.duration.seconds
                    let durMs = durSec.isFinite && durSec > 0 ? Int64(durSec * 1000) : promoted.durationMs
                    if durMs > 0 { progress.durationMs = durMs }
                    ensureAudioSessionActive()
                    player.playImmediately(atRate: playbackRate)
                    viewModel.onPlaybackStarted(durationMs: durMs)
                } else {
                    isBuffering = true
                }
                return
            }
        }

        player.pause()
        queuedNextEpisodeKey = nil
        viewModel.loadEpisode(episodeKey: nextEpisodeKey)
    }

    private func flashUnlockHint() {
        showUnlockHint = true
        unlockHintTask?.cancel()
        unlockHintTask = Task {
            do { try await Task.sleep(for: .seconds(2.5)) } catch { return }
            showUnlockHint = false
        }
    }

    private func persistCurrentProgress() {
        if progress.durationMs > 0 {
            let pos = pendingSeekTargetMs ?? progress.positionMs
            lastPersistedAtMs = Int64(Date().timeIntervalSince1970 * 1000)
            viewModel.persistProgress(positionMs: pos, durationMs: progress.durationMs)
        }
    }

    private func updateIdleTimer() {
        UIApplication.shared.isIdleTimerDisabled = !isCleanedUp && (isPlaying || isBuffering)
    }

    private func exitPlayer() {
        cleanupPlayer()
        onDismiss()
    }

    private func cleanupPlayer() {
        guard !isCleanedUp else { return }
        isCleanedUp = true
        container.isPlayerInPip = false
        unlockHintTask?.cancel()
        unlockHintTask = nil
        debouncedPersistTask?.cancel()
        debouncedPersistTask = nil
        pendingSeekTargetMs = nil
        pendingSeekSettleUntil = nil
        isSeekInFlight = false
        stallStartedAt = nil
        persistCurrentProgress()
        if let token = timeObserverToken {
            player.removeTimeObserver(token)
            timeObserverToken = nil
        }
        statusObservation?.invalidate()
        statusObservation = nil
        timeControlObservation?.invalidate()
        timeControlObservation = nil
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        if let failedEndObserver {
            NotificationCenter.default.removeObserver(failedEndObserver)
            self.failedEndObserver = nil
        }
        if let stalledObserver {
            NotificationCenter.default.removeObserver(stalledObserver)
            self.stalledObserver = nil
        }
        if let audioInterruptionObserver {
            NotificationCenter.default.removeObserver(audioInterruptionObserver)
            self.audioInterruptionObserver = nil
        }
        if let audioRouteChangeObserver {
            NotificationCenter.default.removeObserver(audioRouteChangeObserver)
            self.audioRouteChangeObserver = nil
        }
        if let mediaResetObserver {
            NotificationCenter.default.removeObserver(mediaResetObserver)
            self.mediaResetObserver = nil
        }
        player.pause()
        player.removeAllItems()
        queuedNextEpisodeKey = nil
        pipCoordinator.stopPip()
        pipCoordinator.onPipStateChanged = nil
        nowPlaying.clearRemoteCommands()
        viewModel.shutdown()
        if let originalBrightness { brightnessScreen?.brightness = originalBrightness }
        brightnessScreen = nil
        originalBrightness = nil
        stopAudioSession()
        UIApplication.shared.isIdleTimerDisabled = false
        OrientationManager.shared.unlockAll()
    }

    private func ensureAudioSessionActive() {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .moviePlayback, options: [.allowAirPlay])
            try session.setActive(true)
            hasAudioSession = true
        } catch {
            Self.logger.error("Could not activate playback audio: \(error.localizedDescription)")
        }
    }

    private func stopAudioSession() {
        guard hasAudioSession else { return }
        hasAudioSession = false
        do {
            try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        } catch {
            Self.logger.error("Could not deactivate playback audio: \(error.localizedDescription)")
        }
    }
}
