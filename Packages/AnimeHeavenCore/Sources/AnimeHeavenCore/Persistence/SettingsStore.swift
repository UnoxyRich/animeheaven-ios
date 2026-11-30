import Foundation
import Observation

public struct AppSettings: Sendable, Equatable {
    public var themeId: AhThemeId
    public var defaultViewMode: FeedViewMode
    public var autoPlayNext: Bool
    public var skipOpSeconds: Int
    public var skipPromptEnabled: Bool
    public var doubleTapSeekSeconds: Int
    public var autoLandscapePlayer: Bool
    public var preloadMode: PreloadMode
    public var multilingualSearchEnabled: Bool
    public var videoCacheLimit: VideoCacheLimit
    public var allowLargeCellularBuffer: Bool

    public init(
        themeId: AhThemeId = .dark,
        defaultViewMode: FeedViewMode = .list,
        autoPlayNext: Bool = true,
        skipOpSeconds: Int = 85,
        skipPromptEnabled: Bool = true,
        doubleTapSeekSeconds: Int = 10,
        autoLandscapePlayer: Bool = true,
        preloadMode: PreloadMode = .aggressive,
        multilingualSearchEnabled: Bool = true,
        videoCacheLimit: VideoCacheLimit = .auto,
        allowLargeCellularBuffer: Bool = false
    ) {
        self.themeId = themeId
        self.defaultViewMode = defaultViewMode
        self.autoPlayNext = autoPlayNext
        self.skipOpSeconds = skipOpSeconds
        self.skipPromptEnabled = skipPromptEnabled
        self.doubleTapSeekSeconds = doubleTapSeekSeconds
        self.autoLandscapePlayer = autoLandscapePlayer
        self.preloadMode = preloadMode
        self.multilingualSearchEnabled = multilingualSearchEnabled
        self.videoCacheLimit = videoCacheLimit
        self.allowLargeCellularBuffer = allowLargeCellularBuffer
    }
}

private final class LockedValueBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T

    init(_ initial: T) {
        self.value = initial
    }

    func get() -> T {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ newValue: T) {
        lock.lock()
        value = newValue
        lock.unlock()
    }
}

@MainActor
@Observable
public final class SettingsStore {
    private enum Keys {
        static let theme = "ah_theme_css_key"
        static let viewMode = "ah_default_view_mode"
        static let autoPlayNext = "ah_auto_play_next"
        static let skipOpSeconds = "ah_skip_op_seconds"
        static let skipPromptEnabled = "ah_skip_prompt_enabled"
        static let doubleTapSeekSeconds = "ah_double_tap_seek_seconds"
        static let autoLandscapePlayer = "ah_auto_landscape_player"
        static let preloadMode = "ah_preload_mode"
        static let multilingualSearchEnabled = "ah_multilingual_search_enabled"
        static let videoCacheLimit = "ah_video_cache_limit"
        static let allowLargeCellularBuffer = "ah_allow_large_cellular_buffer"
    }

    @ObservationIgnored
    private let defaults: UserDefaults
    @ObservationIgnored
    private nonisolated let preloadModeBox: LockedValueBox<PreloadMode>
    @ObservationIgnored
    private nonisolated let multilingualSearchBox: LockedValueBox<Bool>
    @ObservationIgnored
    private nonisolated let videoCacheLimitBox: LockedValueBox<VideoCacheLimit>
    @ObservationIgnored
    private nonisolated let allowLargeCellularBufferBox: LockedValueBox<Bool>

    public var themeId: AhThemeId {
        didSet {
            guard themeId != oldValue else { return }
            defaults.set(themeId.cssKey, forKey: Keys.theme)
        }
    }

    public var defaultViewMode: FeedViewMode {
        didSet {
            guard defaultViewMode != oldValue else { return }
            defaults.set(defaultViewMode.rawValue, forKey: Keys.viewMode)
        }
    }

    public var autoPlayNext: Bool {
        didSet {
            guard autoPlayNext != oldValue else { return }
            defaults.set(autoPlayNext, forKey: Keys.autoPlayNext)
        }
    }

    public var skipOpSeconds: Int {
        didSet {
            guard skipOpSeconds != oldValue else { return }
            defaults.set(skipOpSeconds, forKey: Keys.skipOpSeconds)
        }
    }

    public var skipPromptEnabled: Bool {
        didSet {
            guard skipPromptEnabled != oldValue else { return }
            defaults.set(skipPromptEnabled, forKey: Keys.skipPromptEnabled)
        }
    }

    public var doubleTapSeekSeconds: Int {
        didSet {
            guard doubleTapSeekSeconds != oldValue else { return }
            defaults.set(doubleTapSeekSeconds, forKey: Keys.doubleTapSeekSeconds)
        }
    }

    public var autoLandscapePlayer: Bool {
        didSet {
            guard autoLandscapePlayer != oldValue else { return }
            defaults.set(autoLandscapePlayer, forKey: Keys.autoLandscapePlayer)
        }
    }

    public var preloadMode: PreloadMode {
        didSet {
            guard preloadMode != oldValue else { return }
            defaults.set(preloadMode.rawValue, forKey: Keys.preloadMode)
            preloadModeBox.set(preloadMode)
        }
    }

    public var multilingualSearchEnabled: Bool {
        didSet {
            guard multilingualSearchEnabled != oldValue else { return }
            defaults.set(multilingualSearchEnabled, forKey: Keys.multilingualSearchEnabled)
            multilingualSearchBox.set(multilingualSearchEnabled)
        }
    }

    public var videoCacheLimit: VideoCacheLimit {
        didSet {
            guard videoCacheLimit != oldValue else { return }
            defaults.set(videoCacheLimit.rawValue, forKey: Keys.videoCacheLimit)
            videoCacheLimitBox.set(videoCacheLimit)
        }
    }

    public var allowLargeCellularBuffer: Bool {
        didSet {
            guard allowLargeCellularBuffer != oldValue else { return }
            defaults.set(allowLargeCellularBuffer, forKey: Keys.allowLargeCellularBuffer)
            allowLargeCellularBufferBox.set(allowLargeCellularBuffer)
        }
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let loadedTheme = AhThemeId.fromCssKey(defaults.string(forKey: Keys.theme))
        let loadedViewMode = defaults.string(forKey: Keys.viewMode)
            .flatMap(FeedViewMode.init(rawValue:)) ?? .list
        let loadedAutoPlay = defaults.object(forKey: Keys.autoPlayNext) as? Bool ?? true
        let loadedSkipOp = defaults.object(forKey: Keys.skipOpSeconds) as? Int ?? 85
        let loadedSkipPrompt = defaults.object(forKey: Keys.skipPromptEnabled) as? Bool ?? true
        let loadedDoubleTap = defaults.object(forKey: Keys.doubleTapSeekSeconds) as? Int ?? 10
        let loadedAutoLandscape = defaults.object(forKey: Keys.autoLandscapePlayer) as? Bool ?? true
        let loadedPreload = defaults.string(forKey: Keys.preloadMode)
            .flatMap(PreloadMode.init(rawValue:)) ?? .aggressive
        let loadedMultilingual = defaults.object(forKey: Keys.multilingualSearchEnabled) as? Bool ?? true
        let loadedCacheLimit = defaults.string(forKey: Keys.videoCacheLimit)
            .flatMap(VideoCacheLimit.init(rawValue:)) ?? .auto
        let loadedCellularBuffer = defaults.object(forKey: Keys.allowLargeCellularBuffer) as? Bool ?? false

        self.themeId = loadedTheme
        self.defaultViewMode = loadedViewMode
        self.autoPlayNext = loadedAutoPlay
        self.skipOpSeconds = loadedSkipOp
        self.skipPromptEnabled = loadedSkipPrompt
        self.doubleTapSeekSeconds = loadedDoubleTap
        self.autoLandscapePlayer = loadedAutoLandscape
        self.preloadMode = loadedPreload
        self.multilingualSearchEnabled = loadedMultilingual
        self.videoCacheLimit = loadedCacheLimit
        self.allowLargeCellularBuffer = loadedCellularBuffer
        self.preloadModeBox = LockedValueBox(loadedPreload)
        self.multilingualSearchBox = LockedValueBox(loadedMultilingual)
        self.videoCacheLimitBox = LockedValueBox(loadedCacheLimit)
        self.allowLargeCellularBufferBox = LockedValueBox(loadedCellularBuffer)
    }

    public var snapshot: AppSettings {
        AppSettings(
            themeId: themeId,
            defaultViewMode: defaultViewMode,
            autoPlayNext: autoPlayNext,
            skipOpSeconds: skipOpSeconds,
            skipPromptEnabled: skipPromptEnabled,
            doubleTapSeekSeconds: doubleTapSeekSeconds,
            autoLandscapePlayer: autoLandscapePlayer,
            preloadMode: preloadMode,
            multilingualSearchEnabled: multilingualSearchEnabled,
            videoCacheLimit: videoCacheLimit,
            allowLargeCellularBuffer: allowLargeCellularBuffer
        )
    }

    public nonisolated func currentPreloadModeNonisolated() -> PreloadMode {
        preloadModeBox.get()
    }

    public nonisolated func currentMultilingualSearchEnabledNonisolated() -> Bool {
        multilingualSearchBox.get()
    }

    public nonisolated func currentVideoCacheLimitNonisolated() -> VideoCacheLimit {
        videoCacheLimitBox.get()
    }

    public nonisolated func currentAllowLargeCellularBufferNonisolated() -> Bool {
        allowLargeCellularBufferBox.get()
    }
}
