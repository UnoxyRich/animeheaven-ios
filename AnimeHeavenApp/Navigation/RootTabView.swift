import SwiftUI
import AnimeHeavenCore

public enum AppTab: Hashable {
    case home
    case newReleases
    case popular
    case bookmarks
}

public enum AppDestination: Hashable {
    case detail(animeId: String)
    case seasonal(path: String, label: String)
    case tag(String)
    case search
    case settings
}

public struct PlayerPresentation: Identifiable, Hashable {
    public let id = UUID()
    public let episodeKey: String
    public let animeId: String
    public let animeTitle: String
    public let coverUrl: String

    public init(episodeKey: String, animeId: String, animeTitle: String, coverUrl: String) {
        self.episodeKey = episodeKey
        self.animeId = animeId
        self.animeTitle = animeTitle
        self.coverUrl = coverUrl
    }
}

struct RootTabView: View {
    let container: AppContainer
    @Environment(\.ahPalette) private var palette

    @State private var selectedTab: AppTab = .home
    @State private var homePath = NavigationPath()
    @State private var newPath = NavigationPath()
    @State private var popularPath = NavigationPath()
    @State private var bookmarksPath = NavigationPath()
    @State private var activePlayer: PlayerPresentation?
    @State private var isResolvingRandom = false
    #if DEBUG
    @State private var liveTestError: String?
    #endif

    private var homeVM: HomeViewModel { container.homeViewModel }
    private var newVM: CatalogViewModel { container.newViewModel }
    private var popularVM: CatalogViewModel { container.popularViewModel }
    private var bookmarksVM: BookmarksViewModel { container.bookmarksViewModel }

    private var isShowingRootTab: Bool {
        switch selectedTab {
        case .home: return homePath.isEmpty
        case .newReleases: return newPath.isEmpty
        case .popular: return popularPath.isEmpty
        case .bookmarks: return bookmarksPath.isEmpty
        }
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            TabView(selection: $selectedTab) {
                NavigationStack(path: $homePath) {
                    HomeView(
                        viewModel: homeVM,
                        imageCache: container.imageCacheManager,
                        onOpenAnime: { push(.detail(animeId: $0)) },
                        onPlayContinue: { openContinue($0) },
                        onOpenPopular: { selectedTab = .popular },
                        onOpenSeasonal: { path, label in push(.seasonal(path: path, label: label)) },
                        onOpenSearch: { push(.search) },
                        onOpenRandom: { openRandom() },
                        onOpenSettings: { push(.settings) }
                    )
                    .toolbar(.hidden, for: .tabBar)
                    .navigationDestination(for: AppDestination.self) {
                        destinationView($0)
                            .toolbar(.hidden, for: .tabBar)
                    }
                }
                .tag(AppTab.home)

                NavigationStack(path: $newPath) {
                    CatalogView(
                        viewModel: newVM,
                        imageCache: container.imageCacheManager,
                        isRootTab: true,
                        seasonLabel: homeVM.feed?.seasonLabel,
                        onOpenAnime: { push(.detail(animeId: $0)) },
                        onOpenSeasonal: { openCurrentSeason() },
                        onOpenSearch: { push(.search) },
                        onOpenRandom: { openRandom() },
                        onOpenSettings: { push(.settings) }
                    )
                    .toolbar(.hidden, for: .tabBar)
                    .navigationDestination(for: AppDestination.self) {
                        destinationView($0)
                            .toolbar(.hidden, for: .tabBar)
                    }
                }
                .tag(AppTab.newReleases)

                NavigationStack(path: $popularPath) {
                    CatalogView(
                        viewModel: popularVM,
                        imageCache: container.imageCacheManager,
                        isRootTab: true,
                        seasonLabel: homeVM.feed?.seasonLabel,
                        onOpenAnime: { push(.detail(animeId: $0)) },
                        onOpenSeasonal: { openCurrentSeason() },
                        onOpenSearch: { push(.search) },
                        onOpenRandom: { openRandom() },
                        onOpenSettings: { push(.settings) }
                    )
                    .toolbar(.hidden, for: .tabBar)
                    .navigationDestination(for: AppDestination.self) {
                        destinationView($0)
                            .toolbar(.hidden, for: .tabBar)
                    }
                }
                .tag(AppTab.popular)

                NavigationStack(path: $bookmarksPath) {
                    BookmarksView(
                        viewModel: bookmarksVM,
                        imageCache: container.imageCacheManager,
                        seasonLabel: homeVM.feed?.seasonLabel,
                        onOpenAnime: { push(.detail(animeId: $0)) },
                        onPlayContinue: { openContinue($0) },
                        onOpenSeasonal: { openCurrentSeason() },
                        onOpenSearch: { push(.search) },
                        onOpenRandom: { openRandom() },
                        onOpenSettings: { push(.settings) }
                    )
                    .toolbar(.hidden, for: .tabBar)
                    .navigationDestination(for: AppDestination.self) {
                        destinationView($0)
                            .toolbar(.hidden, for: .tabBar)
                    }
                }
                .tag(AppTab.bookmarks)
            }
            .tint(palette.crimson)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if isShowingRootTab {
                    FloatingLiquidGlassTabBar(selectedTab: $selectedTab)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.easeInOut(duration: 0.2), value: isShowingRootTab)

            if isResolvingRandom {
                Color.black.opacity(0.45).ignoresSafeArea()
                ProgressView("Finding random anime...")
                    .padding(20)
                    .background(palette.surfaceElevated, in: RoundedRectangle(cornerRadius: 14))
                    .foregroundStyle(palette.textPrimary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            #if DEBUG
            if let liveTestError {
                Text(liveTestError).accessibilityIdentifier("ci.live-playback-error")
            }
            #endif
        }
        .fullScreenCover(item: $activePlayer) { presentation in
            PlayerView(
                presentation: presentation,
                container: container,
                onDismiss: { activePlayer = nil }
            )
            .environment(\.ahPalette, palette)
        }
        #if DEBUG
        .task {
            guard ProcessInfo.processInfo.arguments.contains("-UITestLivePlayback") else { return }
            do {
                let detail = try await container.repository.getAnimeDetail(animeId: "bzr2a", forceRefresh: true).detail
                guard detail.title == "Gushing over Magical Girls",
                      let episode = detail.episodes.first(where: { $0.numberLabel.trimmingCharacters(in: .whitespacesAndNewlines) == "1" }) else {
                    liveTestError = "The live show or episode 1 could not be resolved"
                    return
                }
                activePlayer = PlayerPresentation(
                    episodeKey: episode.key, animeId: detail.id, animeTitle: detail.title,
                    coverUrl: detail.landscapeCoverUrl ?? detail.posterUrl
                )
            } catch {
                liveTestError = "Live episode lookup failed: \(error.localizedDescription)"
            }
        }
        #endif
    }

    @ViewBuilder
    private func destinationView(_ destination: AppDestination) -> some View {
        switch destination {
        case .detail(let animeId):
            AnimeDetailView(
                animeId: animeId,
                container: container,
                onPlayEpisode: { key, aId, title, cover in
                    activePlayer = PlayerPresentation(
                        episodeKey: key,
                        animeId: aId,
                        animeTitle: title,
                        coverUrl: cover
                    )
                },
                onOpenTag: { push(.tag($0)) },
                onOpenAnime: { push(.detail(animeId: $0)) }
            )
        case .seasonal(let path, let label):
            CatalogView(
                viewModel: CatalogViewModel(
                    kind: .seasonal(path: path, label: label),
                    repository: container.repository,
                    settingsStore: container.settingsStore,
                    preloader: container.preloader,
                    networkPolicy: container.networkPolicy
                ),
                imageCache: container.imageCacheManager,
                isRootTab: false,
                seasonLabel: nil,
                onOpenAnime: { push(.detail(animeId: $0)) },
                onOpenSeasonal: {},
                onOpenSearch: { push(.search) },
                onOpenRandom: { openRandom() },
                onOpenSettings: { push(.settings) }
            )
        case .tag(let tag):
            CatalogView(
                viewModel: CatalogViewModel(
                    kind: .tag(tag),
                    repository: container.repository,
                    settingsStore: container.settingsStore,
                    preloader: container.preloader,
                    networkPolicy: container.networkPolicy
                ),
                imageCache: container.imageCacheManager,
                isRootTab: false,
                seasonLabel: nil,
                onOpenAnime: { push(.detail(animeId: $0)) },
                onOpenSeasonal: {},
                onOpenSearch: { push(.search) },
                onOpenRandom: { openRandom() },
                onOpenSettings: { push(.settings) }
            )
        case .search:
            SearchView(
                container: container,
                onOpenAnime: { push(.detail(animeId: $0)) }
            )
        case .settings:
            SettingsView(container: container)
        }
    }

    private func push(_ destination: AppDestination) {
        switch selectedTab {
        case .home: homePath.append(destination)
        case .newReleases: newPath.append(destination)
        case .popular: popularPath.append(destination)
        case .bookmarks: bookmarksPath.append(destination)
        }
    }

    private func openContinue(_ item: ContinueWatchingItem) {
        activePlayer = PlayerPresentation(
            episodeKey: item.targetEpisodeKey,
            animeId: item.animeId,
            animeTitle: item.animeTitle,
            coverUrl: item.coverUrl
        )
    }

    private func openCurrentSeason() {
        guard let path = homeVM.feed?.seasonPath, !path.isEmpty else { return }
        let label = homeVM.feed?.seasonLabel ?? "Season"
        push(.seasonal(path: path, label: label))
    }

    private func openRandom() {
        guard !isResolvingRandom else { return }
        isResolvingRandom = true
        Task {
            defer { isResolvingRandom = false }
            if let randomId = try? await container.repository.getRandomAnimeId() {
                push(.detail(animeId: randomId))
            }
        }
    }
}
