import AppKit
import MediaPlayer
import SwiftUI
import UniformTypeIdentifiers

/// Centralized detection for the app's test modes. `xcodebuild test` injects the
/// XCTest host process without passing `--run-tests`, so both paths must be
/// recognized by production code that relaxes file-existence checks for tests.
public enum TestEnvironment {
    public static var isRunningTests: Bool {
        if CommandLine.arguments.contains("--run-tests") { return true }
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil { return true }
        return NSClassFromString("XCTestCase") != nil
    }
}

extension Notification.Name {
    public static let openVideoNotification = Notification.Name("FramesOpenVideoNotification")
    static let openFilesPending = Notification.Name("FramesOpenFilesPending")
    public static let returnToDashboardNotification = Notification.Name("FramesReturnToDashboardNotification")
    public static let toggleCommandPaletteNotification = Notification.Name("FramesToggleCommandPaletteNotification")
    public static let requestOpenFilePickerNotification = Notification.Name("FramesRequestOpenFilePickerNotification")
    public static let triggerSnapshotNotification = Notification.Name("FramesTriggerSnapshotNotification")
    public static let playbackEndedNotification = Notification.Name("FramesPlaybackEndedNotification")
    public static let snapshotFailedNotification = Notification.Name("FramesSnapshotFailedNotification")
    static let playNextFileNotification = Notification.Name("FramesPlayNextFileNotification")
}

/// Owns file-open intents across the application delegate and the shared player windows.
@MainActor
@Observable
final class FileOpenQueue {
    static let shared = FileOpenQueue()

    private var pending: [URL] = []
    private var upcoming: [URL] = []
    private(set) var intent = UUID()

    var hasUpcoming: Bool { !upcoming.isEmpty }

    func beginOpen() -> UUID {
        intent = UUID()
        pending.removeAll()
        return intent
    }

    func submit(_ urls: [URL], intent: UUID) {
        guard intent == self.intent, !urls.isEmpty else { return }
        pending = urls
        NotificationCenter.default.post(name: .openFilesPending, object: nil)
    }

    func submit(_ urls: [URL]) {
        submit(urls, intent: beginOpen())
    }

    func takePending() -> [URL] {
        defer { pending.removeAll() }
        return pending
    }

    func setUpcoming(_ urls: [URL]) {
        upcoming = urls
    }

    func next() -> URL? {
        guard !upcoming.isEmpty else { return nil }
        return upcoming.removeFirst()
    }

    func clear() {
        _ = beginOpen()
        upcoming.removeAll()
    }
}

@MainActor
final class FramesNowPlaying {
    struct State: Equatable {
        let url: URL
        let title: String
        let audioMetadata: AudioNowPlayingMetadata
        let duration: Double
        let rate: Float
        let isPlaying: Bool
        let isBuffering: Bool
        let isAudioOnly: Bool
        let hasUpcoming: Bool
        // Observe only seeks and paused position changes. The system advances
        // elapsed time using the published playback rate.
        let positionRevision: UInt64

        init?(engine: VideoPlayerEngine, queue: FileOpenQueue) {
            guard let url = engine.currentURL, engine.playbackError == nil, !engine.hasEnded else { return nil }
            self.url = url
            audioMetadata = engine.isAudioOnly ? engine.audioNowPlayingMetadata : AudioNowPlayingMetadata()
            let fallbackTitle = engine.metadata.title.isEmpty ? url.deletingPathExtension().lastPathComponent : engine.metadata.title
            title = audioMetadata.title ?? fallbackTitle
            duration = engine.duration.isFinite ? engine.duration : 0
            rate = min(max(engine.playbackRate, 0.25), 4)
            isPlaying = engine.isPlaying
            isBuffering = engine.isBuffering
            isAudioOnly = engine.isAudioOnly
            hasUpcoming = queue.hasUpcoming
            positionRevision = engine.playbackPositionRevision
        }
    }

    private let center = MPNowPlayingInfoCenter.default()
    private let remote = MPRemoteCommandCenter.shared()
    private var registrations: [(MPRemoteCommand, Any)] = []
    private var publishedState: State?

    func update(_ state: State?, engine: VideoPlayerEngine) {
        guard publishedState != state else { return }
        publishedState = state
        guard let state else {
            for (command, token) in registrations {
                command.removeTarget(token)
                command.isEnabled = false
            }
            registrations.removeAll()
            center.nowPlayingInfo = nil
            center.playbackState = .stopped
            return
        }

        if registrations.isEmpty {
            register(remote.playCommand, engine: engine) { engine, _ in engine.play() }
            register(remote.pauseCommand, engine: engine) { engine, _ in engine.pause() }
            register(remote.togglePlayPauseCommand, engine: engine) { engine, _ in engine.togglePlayPause() }
            register(remote.changePlaybackPositionCommand, engine: engine) { engine, event in
                guard let position = event as? MPChangePlaybackPositionCommandEvent, engine.duration > 0 else { return }
                engine.seek(to: position.positionTime, exact: true)
            }
            register(remote.nextTrackCommand, engine: engine) { engine, _ in
                guard FileOpenQueue.shared.hasUpcoming else { return }
                NotificationCenter.default.post(name: .playNextFileNotification, object: engine)
            }
        }
        remote.playCommand.isEnabled = true
        remote.pauseCommand.isEnabled = true
        remote.togglePlayPauseCommand.isEnabled = true
        remote.changePlaybackPositionCommand.isEnabled = state.duration > 0
        remote.nextTrackCommand.isEnabled = state.hasUpcoming

        let running = state.isPlaying && !state.isBuffering
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: state.title,
            MPNowPlayingInfoPropertyMediaType: (state.isAudioOnly ? MPNowPlayingInfoMediaType.audio : .video).rawValue,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: state.rate,
            MPNowPlayingInfoPropertyPlaybackRate: running ? state.rate : 0
        ]
        if let artist = state.audioMetadata.artist { info[MPMediaItemPropertyArtist] = artist }
        if let album = state.audioMetadata.album { info[MPMediaItemPropertyAlbumTitle] = album }
        if let artwork = state.audioMetadata.artwork { info[MPMediaItemPropertyArtwork] = artwork }
        if state.duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = state.duration }
        if engine.currentTime.isFinite { info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = engine.currentTime }
        center.nowPlayingInfo = info
        center.playbackState = state.isPlaying ? .playing : .paused
    }

    private func register(
        _ command: MPRemoteCommand,
        engine: VideoPlayerEngine,
        action: @escaping @MainActor (VideoPlayerEngine, MPRemoteCommandEvent) -> Void
    ) {
        let token = command.addTarget { [weak engine] event in
            Task { @MainActor in
                guard let engine, engine.currentURL != nil, engine.playbackError == nil, !engine.hasEnded else { return }
                action(engine, event)
            }
            return .success
        }
        registrations.append((command, token))
    }
}

@main
struct framesApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @State private var engine = VideoPlayerEngine()
    @State private var showsLaunchSplash = !TestEnvironment.isRunningTests
    @State private var nowPlaying = FramesNowPlaying()

    private var nowPlayingState: FramesNowPlaying.State? {
        guard !TestEnvironment.isRunningTests else { return nil }
        return FramesNowPlaying.State(engine: engine, queue: .shared)
    }

    init() {
        UserDefaults.standard.register(defaults: [
            "NSQuitAlwaysKeepsWindows": false,
            "ApplePersistenceIgnoreState": true
        ])
        NSWindow.allowsAutomaticWindowTabbing = false
        ThemeManager.shared.applyAppearance()
    }

    var body: some Scene {
        WindowGroup {
            ContentView(engine: engine)
                .font(.system(size: 13))
                .overlay {
                    if showsLaunchSplash && engine.currentURL == nil {
                        SplashScreenView { showsLaunchSplash = false }
                            .preferredColorScheme(ThemeManager.shared.mode.colorScheme)
                    }
                }
                .onChange(of: engine.currentURL) { _, url in
                    if url != nil { showsLaunchSplash = false }
                }
                .onChange(of: nowPlayingState, initial: true) { _, state in
                    guard !TestEnvironment.isRunningTests else { return }
                    nowPlaying.update(state, engine: engine)
                }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 980, height: 620)
        .commands {
            SwiftUI.CommandGroup(after: .appInfo) {
                Button("Check for Updates...") {
                    UpdateManager.shared.checkForUpdates(manual: true)
                }
            }

            SwiftUI.CommandGroup(replacing: .appSettings) {
                Button("Settings...") {
                    SettingsManager.shared.toggleSettings()
                }
                .keyboardShortcut(",", modifiers: .command)
            }

            SwiftUI.CommandGroup(replacing: .newItem) {
                Button("Open File...") {
                    openFileDialog()
                }
                .keyboardShortcut("o", modifiers: .command)

                Divider()

                Button("Close Window") {
                    NSApp.keyWindow?.performClose(nil)
                }
                .keyboardShortcut("w", modifiers: .command)
            }

            SwiftUI.CommandMenu("Playback") {
                Group {
                    Button(engine.isPlaying ? "Pause" : "Play") {
                        engine.togglePlayPause()
                    }
                    .disabled(engine.currentURL == nil)

                    let skipInterval = SettingsManager.shared.defaultSkipInterval
                    Button("Skip Back \(skipInterval) Seconds") {
                        engine.skip(seconds: -Double(skipInterval))
                    }
                    .disabled(engine.duration <= 0)
                    Button("Skip Forward \(skipInterval) Seconds") {
                        engine.skip(seconds: Double(skipInterval))
                    }
                    .disabled(engine.duration <= 0)

                    Divider()

                    Menu("Playback Speed") {
                        ForEach(SpeedSelectorPanel.presets, id: \.self) { rate in
                            Button {
                                engine.playbackRate = rate
                            } label: {
                                if engine.playbackRate == rate {
                                    Label(LiquidGlassHUD.formatRate(rate), systemImage: "checkmark")
                                } else {
                                    Text(LiquidGlassHUD.formatRate(rate))
                                }
                            }
                        }
                    }
                    .disabled(engine.currentURL == nil)

                    Picker("Audio Track", selection: Binding(
                        get: { engine.selectedAudioTrack?.id },
                        set: { id in
                            if let track = engine.availableAudioTracks.first(where: { $0.id == id }) {
                                engine.selectAudioTrack(track)
                            }
                        }
                    )) {
                        ForEach(engine.availableAudioTracks) { track in
                            Text(track.title).tag(Optional(track.id))
                        }
                    }
                    .disabled(engine.availableAudioTracks.isEmpty)

                    Picker("Subtitles", selection: Binding(
                        get: { engine.selectedSubtitleTrack.id },
                        set: { id in
                            if let track = engine.availableSubtitleTracks.first(where: { $0.id == id }) {
                                engine.selectSubtitleTrack(track)
                            }
                        }
                    )) {
                        ForEach(engine.availableSubtitleTracks) { track in
                            Text(track.title).tag(track.id)
                        }
                    }
                    .disabled(engine.currentURL == nil || engine.availableSubtitleTracks.count <= 1)

                    Menu("Chapters") {
                        if engine.chapters.isEmpty {
                            Button("No Chapters Available") {}.disabled(true)
                        } else {
                            ChapterCommands(engine: engine)
                        }
                    }

                    Button(PictureInPictureManager.shared.isPictureInPicture
                        ? "Exit Picture in Picture" : "Enter Picture in Picture") {
                        PictureInPictureManager.shared.toggle(engine: engine)
                    }
                    .disabled(!PictureInPictureManager.shared.canToggle(for: engine))
                }
                .disabled(!KeyboardHandler.acceptsPlaybackCommands)
            }

            SwiftUI.CommandGroup(after: .help) {
                Link("Frames Website", destination: URL(string: "https://whoavidwivedi.github.io/frames-website/")!)
            }

            SwiftUI.CommandGroup(replacing: .sidebar) {
                Button(WindowManager.shared.isAnyFullscreen ? "Exit Full Screen" : "Enter Full Screen") {
                    WindowManager.shared.toggleNativeFullscreen()
                }
                .keyboardShortcut("f", modifiers: [.control, .command])
            }
        }
    }

    private func openFileDialog() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = MediaSupport.contentTypes
        panel.message = "Choose a video or audio file to open in Frames"

        if panel.runModal() == .OK {
            FileOpenQueue.shared.submit(panel.urls)
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSWindow.allowsAutomaticWindowTabbing = false
        for window in NSApp.windows {
            window.tabbingMode = .disallowed
        }


        if let mainMenu = NSApp.mainMenu {
            Self.cleanTabBarMenuItems(from: mainMenu)
            Self.deduplicateMenus(in: mainMenu)
        }

        DispatchQueue.main.async {
            if let mainMenu = NSApp.mainMenu {
                Self.cleanTabBarMenuItems(from: mainMenu)
                Self.deduplicateMenus(in: mainMenu)
            }
            for window in NSApp.windows {
                window.tabbingMode = .disallowed
                window.standardWindowButton(.closeButton)?.isHidden = false
                window.standardWindowButton(.miniaturizeButton)?.isHidden = false
                window.standardWindowButton(.zoomButton)?.isHidden = false
            }
        }

        NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: nil,
            queue: .main
        ) { notification in
            if let window = notification.object as? NSWindow {
                window.tabbingMode = .disallowed
                window.standardWindowButton(.closeButton)?.isHidden = false
                window.standardWindowButton(.miniaturizeButton)?.isHidden = false
                window.standardWindowButton(.zoomButton)?.isHidden = false
            }
        }

        NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeMainNotification,
            object: nil,
            queue: .main
        ) { notification in
            MainActor.assumeIsolated {
                if let window = notification.object as? NSWindow {
                    window.tabbingMode = .disallowed
                    window.standardWindowButton(.closeButton)?.isHidden = false
                    window.standardWindowButton(.miniaturizeButton)?.isHidden = false
                    window.standardWindowButton(.zoomButton)?.isHidden = false
                }
            }
        }

        NotificationCenter.default.addObserver(
            forName: NSMenu.didBeginTrackingNotification,
            object: nil,
            queue: .main
        ) { notification in
            MainActor.assumeIsolated {
                if let menu = notification.object as? NSMenu {
                    AppDelegate.cleanTabBarMenuItems(from: menu)
                }
                if let mainMenu = NSApp.mainMenu {
                    AppDelegate.cleanTabBarMenuItems(from: mainMenu)
                }
            }
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        FileOpenQueue.shared.submit(urls)
    }

    private static let tabActionSelectors: Set<String> = [
        "toggleTabBar:",
        "_toggleTabBar:",
        "toggleTabOverview:",
        "_toggleTabOverview:",
        "toggleShowAllViews:",
        "_toggleShowAllViews:",
        "toggleShowAllTabs:",
        "_toggleShowAllTabs:"
    ]

    @discardableResult
    public static func cleanTabBarMenuItems(from menu: NSMenu) -> Int {
        var removedCount = 0
        var index = menu.items.count - 1
        while index >= 0 {
            let item = menu.items[index]
            let actionString = item.action.map { NSStringFromSelector($0) } ?? ""
            let title = item.title

            let lowerAction = actionString.lowercased()
            let matchesAction = tabActionSelectors.contains(actionString) ||
                                lowerAction.contains("toggletabbar") ||
                                lowerAction.contains("toggletaboverview") ||
                                lowerAction.contains("toggleshowallviews") ||
                                lowerAction.contains("toggleshowalltabs")

            let matchesTitle = title.localizedCaseInsensitiveContains("Tab Bar") ||
                               title.localizedCaseInsensitiveContains("All Tabs") ||
                               title.localizedCaseInsensitiveContains("Tab Overview")

            if matchesAction || matchesTitle {
                menu.removeItem(at: index)
                removedCount += 1
            } else if let submenu = item.submenu {
                removedCount += cleanTabBarMenuItems(from: submenu)
            }
            index -= 1
        }

        pruneDividers(in: menu)
        return removedCount
    }

    public static func pruneDividers(in menu: NSMenu) {
        var i = 0
        while i < menu.items.count {
            if menu.items[i].isSeparatorItem {
                while i + 1 < menu.items.count && menu.items[i + 1].isSeparatorItem {
                    menu.removeItem(at: i + 1)
                }
            }
            i += 1
        }

        while let first = menu.items.first, first.isSeparatorItem {
            menu.removeItem(at: 0)
        }

        while let last = menu.items.last, last.isSeparatorItem {
            menu.removeItem(at: menu.items.count - 1)
        }
    }

    @discardableResult
    public static func deduplicateMenus(in mainMenu: NSMenu) -> Int {
        var seenTitles = Set<String>()
        var removed = 0
        var index = 0
        while index < mainMenu.items.count {
            let item = mainMenu.items[index]
            let title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !title.isEmpty {
                if seenTitles.contains(title) {
                    mainMenu.removeItem(at: index)
                    removed += 1
                    continue
                } else {
                    seenTitles.insert(title)
                }
            }
            index += 1
        }
        return removed
    }
}
