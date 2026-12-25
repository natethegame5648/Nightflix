import AVFoundation
import Combine
import Foundation
import MediaPlayer
import OSLog
import UIKit
import WebKit

@MainActor
final class AirPlayPlaybackSession: ObservableObject {
    enum RouteState: Equatable {
        case local
        case selecting
        case connected(String)
    }

    private enum PlaybackState {
        case unknown
        case playing
        case paused
        case ended
    }

    private enum SuspensionReason: Hashable {
        case routePicker
        case audioInterruption
    }

    @Published private(set) var routeState: RouteState = .local
    @Published private(set) var isRoutePickerPresented = false

    let mediaControlToken = UUID().uuidString

    private let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "NightFlix",
        category: "AirPlay"
    )
    private let audioSession = AVAudioSession.sharedInstance()
    private let nowPlayingCenter = MPNowPlayingInfoCenter.default()
    private let remoteCommandCenter = MPRemoteCommandCenter.shared()

    private weak var webView: WKWebView?
    private var item: WatchItem?
    private var latestProgress: PlayerProgressEvent?
    private var playbackState: PlaybackState = .unknown
    private var artwork: MPMediaItemArtwork?
    private var artworkTask: Task<Void, Never>?
    private var routeObserver: NSObjectProtocol?
    private var interruptionObserver: NSObjectProtocol?
    private var commandTargets: [(MPRemoteCommand, Any)] = []
    private var suspensionReasons = Set<SuspensionReason>()
    private var wasPlayingBeforeInterruption = false

    var connectedDeviceName: String? {
        guard case .connected(let name) = routeState else { return nil }
        return name
    }

    func start(for item: WatchItem) {
        guard self.item?.id != item.id else {
            refreshRouteState()
            return
        }
        if self.item != nil {
            stop()
        }
        self.item = item

        do {
            try audioSession.setCategory(.playback, mode: .moviePlayback)
            try audioSession.setActive(true)
        } catch {
            logger.error("Could not activate the playback audio session: \(error.localizedDescription, privacy: .private)")
        }

        registerForAudioSessionNotifications()
        registerRemoteCommands()
        refreshRouteState()
        loadArtwork(for: item)
    }

    func stop() {
        artworkTask?.cancel()
        artworkTask = nil
        removeAudioSessionObservers()
        removeRemoteCommands()
        suspensionReasons.removeAll()
        isRoutePickerPresented = false
        wasPlayingBeforeInterruption = false
        item = nil
        latestProgress = nil
        playbackState = .unknown
        artwork = nil
        routeState = .local

        nowPlayingCenter.nowPlayingInfo = nil
        nowPlayingCenter.playbackState = .stopped

        do {
            try audioSession.setActive(false, options: .notifyOthersOnDeactivation)
        } catch {
            logger.error("Could not deactivate the playback audio session: \(error.localizedDescription, privacy: .private)")
        }
    }

    func attach(_ webView: WKWebView) {
        guard self.webView !== webView else { return }
        self.webView = webView
        applyMediaSuspensionState()
        updateRemoteCommandAvailability()
    }

    func detach(_ webView: WKWebView) {
        guard self.webView === webView else { return }
        self.webView = nil
        updateRemoteCommandAvailability()
    }

    func willPresentRoutePicker() {
        guard item != nil else { return }
        isRoutePickerPresented = true
        refreshRouteState()
        suspendMedia(for: .routePicker)
    }

    func didEndPresentingRoutePicker() {
        guard item != nil else { return }
        isRoutePickerPresented = false
        suspensionReasons.remove(.routePicker)
        refreshRouteState()
        applyMediaSuspensionState()
    }

    func receive(_ event: PlayerProgressEvent) {
        guard item != nil else { return }
        latestProgress = event

        switch event.kind {
        case .play:
            playbackState = .playing
        case .pause:
            playbackState = .paused
        case .ended:
            playbackState = .ended
        case .timeUpdate, .progress:
            if playbackState == .unknown {
                playbackState = .playing
            }
        case .seeked, .playerStatus:
            break
        }

        updateNowPlayingInfo()
        updateRemoteCommandAvailability()
    }

    func recordMediaCommandFailure(_ command: String) {
        logger.error("The embedded media element rejected the native \(command, privacy: .public) command.")
    }

    func refreshRouteState() {
        let airPlayOutput = audioSession.currentRoute.outputs.first { $0.portType == .airPlay }
        if let airPlayOutput {
            routeState = .connected(airPlayOutput.portName)
        } else {
            routeState = isRoutePickerPresented ? .selecting : .local
        }
    }

    private func registerForAudioSessionNotifications() {
        let notificationCenter = NotificationCenter.default
        routeObserver = notificationCenter.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: audioSession,
            queue: .main
        ) { [weak self] notification in
            Task { @MainActor [weak self] in
                self?.handleRouteChange(notification)
            }
        }
        interruptionObserver = notificationCenter.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: audioSession,
            queue: .main
        ) { [weak self] notification in
            Task { @MainActor [weak self] in
                self?.handleInterruption(notification)
            }
        }
    }

    private func removeAudioSessionObservers() {
        let notificationCenter = NotificationCenter.default
        if let routeObserver {
            notificationCenter.removeObserver(routeObserver)
            self.routeObserver = nil
        }
        if let interruptionObserver {
            notificationCenter.removeObserver(interruptionObserver)
            self.interruptionObserver = nil
        }
    }

    private func handleRouteChange(_ notification: Notification) {
        guard item != nil else { return }
        let previousState = routeState
        refreshRouteState()
        guard previousState != routeState else { return }

        switch routeState {
        case .connected(let name):
            logger.info("AirPlay route connected: \(name, privacy: .private)")
        case .local:
            logger.info("AirPlay route disconnected; using the current local route.")
        case .selecting:
            break
        }
    }

    private func handleInterruption(_ notification: Notification) {
        guard item != nil else { return }
        guard let rawType = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: rawType) else {
            logger.error("Received an audio interruption notification without a valid type.")
            return
        }

        switch type {
        case .began:
            wasPlayingBeforeInterruption = playbackState == .playing
            suspendMedia(for: .audioInterruption)
            logger.info("Playback suspended for an audio interruption.")
        case .ended:
            let rawOptions = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let options = AVAudioSession.InterruptionOptions(rawValue: rawOptions)
            suspensionReasons.remove(.audioInterruption)
            applyMediaSuspensionState()

            if wasPlayingBeforeInterruption, options.contains(.shouldResume) {
                do {
                    try audioSession.setActive(true)
                    if suspensionReasons.isEmpty {
                        sendMediaCommand("play")
                    }
                } catch {
                    logger.error("Could not reactivate playback after an audio interruption: \(error.localizedDescription, privacy: .private)")
                }
            }
            wasPlayingBeforeInterruption = false
            logger.info("Audio interruption ended.")
        @unknown default:
            logger.error("Received an unknown audio interruption type.")
        }
    }

    private func suspendMedia(for reason: SuspensionReason) {
        suspensionReasons.insert(reason)
        applyMediaSuspensionState()
    }

    private func applyMediaSuspensionState() {
        webView?.setAllMediaPlaybackSuspended(!suspensionReasons.isEmpty, completionHandler: nil)
        updateRemoteCommandAvailability()
    }

    private func registerRemoteCommands() {
        removeRemoteCommands()

        addTarget(for: remoteCommandCenter.playCommand) { [weak self] in
            guard let self else { return }
            self.sendMediaCommand("play")
        }

        addTarget(for: remoteCommandCenter.pauseCommand) { [weak self] in
            guard let self else { return }
            self.sendMediaCommand("pause")
        }

        addTarget(for: remoteCommandCenter.togglePlayPauseCommand) { [weak self] in
            guard let self else { return }
            self.sendMediaCommand(self.playbackState == .playing ? "pause" : "play")
        }

        let positionCommand = remoteCommandCenter.changePlaybackPositionCommand
        let positionToken = positionCommand.addTarget { [weak self] commandEvent in
            guard let self,
                  let event = commandEvent as? MPChangePlaybackPositionCommandEvent else {
                return .commandFailed
            }
            Task { @MainActor [weak self] in
                self?.sendMediaCommand("seek", position: event.positionTime)
            }
            return .success
        }
        commandTargets.append((positionCommand, positionToken))

        remoteCommandCenter.skipForwardCommand.preferredIntervals = [10]
        addTarget(for: remoteCommandCenter.skipForwardCommand) { [weak self] in
            guard let self, let latestProgress = self.latestProgress else { return }
            self.sendMediaCommand("seek", position: latestProgress.currentTime + 10)
        }

        remoteCommandCenter.skipBackwardCommand.preferredIntervals = [10]
        addTarget(for: remoteCommandCenter.skipBackwardCommand) { [weak self] in
            guard let self, let latestProgress = self.latestProgress else { return }
            self.sendMediaCommand("seek", position: max(latestProgress.currentTime - 10, 0))
        }
        updateRemoteCommandAvailability()
    }

    private func addTarget(for command: MPRemoteCommand, action: @escaping () -> Void) {
        let token = command.addTarget { _ in
            Task { @MainActor in
                action()
            }
            return .success
        }
        commandTargets.append((command, token))
    }

    private func removeRemoteCommands() {
        for (command, token) in commandTargets {
            command.removeTarget(token)
        }
        commandTargets.removeAll()

        remoteCommandCenter.playCommand.isEnabled = false
        remoteCommandCenter.pauseCommand.isEnabled = false
        remoteCommandCenter.togglePlayPauseCommand.isEnabled = false
        remoteCommandCenter.changePlaybackPositionCommand.isEnabled = false
        remoteCommandCenter.skipForwardCommand.isEnabled = false
        remoteCommandCenter.skipBackwardCommand.isEnabled = false
    }

    private func updateRemoteCommandAvailability() {
        let canControlPlayback = item != nil && webView != nil && suspensionReasons.isEmpty
        remoteCommandCenter.playCommand.isEnabled = canControlPlayback
        remoteCommandCenter.pauseCommand.isEnabled = canControlPlayback
        remoteCommandCenter.togglePlayPauseCommand.isEnabled = canControlPlayback
        let canSeek = canControlPlayback && (latestProgress?.duration ?? 0) > 0
        remoteCommandCenter.changePlaybackPositionCommand.isEnabled = canSeek
        remoteCommandCenter.skipForwardCommand.isEnabled = canSeek
        remoteCommandCenter.skipBackwardCommand.isEnabled = canSeek
    }

    @discardableResult
    private func sendMediaCommand(_ command: String, position: Double? = nil) -> Bool {
        guard item != nil else {
            logger.error("Cannot deliver a native media command without an active player.")
            return false
        }
        guard suspensionReasons.isEmpty else {
            logger.error("Cannot deliver the \(command, privacy: .public) command while playback is suspended.")
            return false
        }
        guard let webView else {
            logger.error("Cannot deliver the \(command, privacy: .public) command because the player WebView is unavailable.")
            return false
        }
        if let position, !position.isFinite {
            logger.error("Rejected a native seek command with a non-finite position.")
            return false
        }

        var message: [String: Any] = [
            "type": "NIGHTFLIX_MEDIA_COMMAND",
            "token": mediaControlToken,
            "command": command
        ]
        if let position {
            message["position"] = position
        }

        guard let data = try? JSONSerialization.data(withJSONObject: message),
              let json = String(data: data, encoding: .utf8) else {
            logger.error("Could not encode a native media command.")
            return false
        }

        webView.evaluateJavaScript("window.postMessage(\(json), '*')") { [weak self] _, error in
            guard let error else { return }
            self?.logger.error("Could not deliver a native media command: \(error.localizedDescription, privacy: .private)")
        }
        return true
    }

    private func loadArtwork(for item: WatchItem) {
        artworkTask?.cancel()
        guard let url = item.posterURL else { return }

        artworkTask = Task { [weak self] in
            do {
                let (data, _) = try await URLSession.shared.data(from: url)
                guard !Task.isCancelled, let image = UIImage(data: data) else { return }
                self?.artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
                self?.updateNowPlayingInfo()
            } catch is CancellationError {
                return
            } catch {
                self?.logger.error("Could not load Now Playing artwork: \(error.localizedDescription, privacy: .private)")
            }
        }
    }

    private func updateNowPlayingInfo() {
        guard let item, let latestProgress, playbackState != .unknown else { return }

        var info: [String: Any] = [
            MPMediaItemPropertyTitle: item.title,
            MPMediaItemPropertyArtist: "Nightflix",
            MPNowPlayingInfoPropertyElapsedPlaybackTime: latestProgress.currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: playbackState == .playing ? 1.0 : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.video.rawValue
        ]

        if latestProgress.duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = latestProgress.duration
        }
        if item.type == .tv, let season = latestProgress.season ?? item.season,
           let episode = latestProgress.episode ?? item.episode {
            let episodeName = season == item.season && episode == item.episode
                ? item.episodeName.map { " · \($0)" } ?? ""
                : ""
            info[MPMediaItemPropertyAlbumTitle] = "Season \(season), Episode \(episode)\(episodeName)"
        }
        if let artwork {
            info[MPMediaItemPropertyArtwork] = artwork
        }

        nowPlayingCenter.nowPlayingInfo = info
        switch playbackState {
        case .playing:
            nowPlayingCenter.playbackState = .playing
        case .paused:
            nowPlayingCenter.playbackState = .paused
        case .ended, .unknown:
            nowPlayingCenter.playbackState = .stopped
        }
    }
}
