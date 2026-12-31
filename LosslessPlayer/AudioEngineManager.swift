import SwiftUI
import AVFoundation
import MediaPlayer
import ActivityKit
import Combine

private enum DarwinCommandBridge {
    static let internalNotification = Notification.Name("LosslessPlayerDarwinCommand")
    private static var isRegistered = false

    static func registerIfNeeded() {
        guard !isRegistered else { return }
        isRegistered = true
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        for command in PlaybackCommand.allCases {
            CFNotificationCenterAddObserver(
                center,
                nil,
                { _, _, name, _, _ in
                    guard let raw = name?.rawValue as String?,
                          let cmd = PlaybackCommand(rawValue: raw) else { return }
                    DispatchQueue.main.async {
                        NotificationCenter.default.post(
                            name: DarwinCommandBridge.internalNotification,
                            object: cmd
                        )
                    }
                },
                command.rawValue as CFString,
                nil,
                .deliverImmediately
            )
        }
    }
}

final class AudioEngineManager: ObservableObject {
    @Published var isPlaying = false
    @Published var currentTrack: TrackItem?
    @Published var trackTitle = "Нет трека"
    @Published var trackArtist = "Импортируйте файлы"
    @Published var formatBadge = "—"
    @Published var artwork: UIImage?
    @Published var currentTime: TimeInterval = 0
    @Published var duration: TimeInterval = 0
    @Published var errorMessage: String?

    @Published var repeatMode: RepeatMode = .off
    @Published var isShuffleEnabled = false
    @Published var queueContextTitle: String = "Все треки"
    @Published private(set) var queue: [TrackItem] = []
    @Published private(set) var upNextQueue: [TrackItem] = []

    @Published var routeName = "—"
    @Published var portType = "—"
    @Published var sessionSampleRate: Double = 0
    @Published var sessionChannels: Int = 0
    @Published var ioBufferMs: Double = 0
    @Published var outputLatencyMs: Double = 0

    @Published var fileSampleRate: Double = 0
    @Published var fileChannels: Int = 0

    @Published var tapSampleRate: Double = 0
    @Published var tapChannels: Int = 0
    @Published var tapFrameLength: Int = 0
    @Published var peakDBFS: Float = -96.0
    @Published var rmsDBFS: Float = -96.0

    var resolveTrackURL: ((TrackItem) -> URL)?

    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private let session = AVAudioSession.sharedInstance()

    private var audioFile: AVAudioFile?
    private var seekFrameOffset: AVAudioFramePosition = 0
    private var totalFrames: AVAudioFramePosition = 0
    private var isTapInstalled = false
    private var isEngineConfigured = false
    private var timer: Timer?
    private var scheduleToken = UUID()
    private var currentActivity: Activity<PlaybackActivityAttributes>?
    private var lastActivityUpdate: Date = .distantPast

    private var shuffleWasEnabledBeforeRepeatOne = false
    private var playbackHistory: [TrackItem] = []

    init() {
        DarwinCommandBridge.registerIfNeeded()
        setupRemoteCommands()
        updateRouteInfo()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleRouteChange),
            name: AVAudioSession.routeChangeNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleInterruption),
            name: AVAudioSession.interruptionNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleDarwinCommand(_:)),
            name: DarwinCommandBridge.internalNotification,
            object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        timer?.invalidate()
        removeOutputTap()
        engine.stop()
        endLiveActivity()
    }

    func toggleRepeatMode() {
        let previous = repeatMode
        repeatMode.toggleNext()

        if repeatMode == .one {
            shuffleWasEnabledBeforeRepeatOne = isShuffleEnabled
            if isShuffleEnabled {
                isShuffleEnabled = false
            }
        } else if previous == .one {
            isShuffleEnabled = shuffleWasEnabledBeforeRepeatOne
        }
    }

    func toggleShuffle() {
        if repeatMode == .one {
            isShuffleEnabled = false
            shuffleWasEnabledBeforeRepeatOne = false
            return
        }
        isShuffleEnabled.toggle()
        shuffleWasEnabledBeforeRepeatOne = isShuffleEnabled
    }

    func playTrack(_ track: TrackItem, in list: [TrackItem], contextTitle: String) {
        if !list.isEmpty {
            queue = list
        } else if !queue.contains(track) {
            queue = [track]
        }
        queueContextTitle = contextTitle
        if let current = currentTrack, current.id != track.id {
            playbackHistory.append(current)
            if playbackHistory.count > 100 {
                playbackHistory.removeFirst()
            }
        }
        guard let url = resolveTrackURL?(track) else {
            errorMessage = "Не найден путь к файлу трека."
            return
        }
        loadAndPlay(track: track, url: url)
    }

    func enqueuePlayNext(_ track: TrackItem) {
        upNextQueue.removeAll { $0.id == track.id }
        upNextQueue.insert(track, at: 0)
    }

    func syncQueue(with availableTracks: [TrackItem]) {
        let validIDs = Set(availableTracks.map { $0.id })
        queue = queue.filter { validIDs.contains($0.id) }
        upNextQueue = upNextQueue.filter { validIDs.contains($0.id) }
        playbackHistory = playbackHistory.filter { validIDs.contains($0.id) }
        if queue.isEmpty && !availableTracks.isEmpty {
            queue = availableTracks
            queueContextTitle = "Все треки"
        }
    }

    func playNext(automatic: Bool = false) {
        if automatic && repeatMode == .one, let current = currentTrack, let url = resolveTrackURL?(current) {
            loadAndPlay(track: current, url: url)
            return
        }

        if let nextUp = upNextQueue.first {
            upNextQueue.removeFirst()
            if let current = currentTrack {
                playbackHistory.append(current)
            }
            if let url = resolveTrackURL?(nextUp) {
                loadAndPlay(track: nextUp, url: url)
            }
            return
        }

        guard !queue.isEmpty else { return }

        if isShuffleEnabled && queue.count > 1 {
            let candidates = queue.filter { $0.id != currentTrack?.id }
            if let picked = candidates.randomElement(), let url = resolveTrackURL?(picked) {
                if let current = currentTrack {
                    playbackHistory.append(current)
                }
                loadAndPlay(track: picked, url: url)
            }
            return
        }

        guard let current = currentTrack,
              let idx = queue.firstIndex(where: { $0.id == current.id }) else {
            if let first = queue.first, let url = resolveTrackURL?(first) {
                loadAndPlay(track: first, url: url)
            }
            return
        }

        let nextIdx = idx + 1
        if nextIdx < queue.count {
            let target = queue[nextIdx]
            playbackHistory.append(current)
            if let url = resolveTrackURL?(target) {
                loadAndPlay(track: target, url: url)
            }
        } else if repeatMode == .all || !automatic {
            let target = queue[0]
            playbackHistory.append(current)
            if let url = resolveTrackURL?(target) {
                loadAndPlay(track: target, url: url)
            }
        } else {
            isPlaying = false
            currentTime = 0
            seekFrameOffset = 0
            timer?.invalidate()
            updateNowPlayingInfo()
            startOrUpdateLiveActivity(force: true)
        }
    }

    func playPrevious() {
        if currentTime > 3.0, audioFile != nil {
            seek(to: 0)
            return
        }

        if let prev = playbackHistory.popLast(), let url = resolveTrackURL?(prev) {
            loadAndPlay(track: prev, url: url)
            return
        }

        guard !queue.isEmpty else { return }
        guard let current = currentTrack,
              let idx = queue.firstIndex(where: { $0.id == current.id }) else {
            if let first = queue.first, let url = resolveTrackURL?(first) {
                loadAndPlay(track: first, url: url)
            }
            return
        }

        let prevIdx = (idx - 1 + queue.count) % queue.count
        let target = queue[prevIdx]
        if let url = resolveTrackURL?(target) {
            loadAndPlay(track: target, url: url)
        }
    }

    private func configureSession() {
        do {
            try session.setCategory(.playback, mode: .default)
            try? session.setPreferredSampleRate(48000)
            try session.setActive(true)
            errorMessage = nil
        } catch {
            errorMessage = "Ошибка AVAudioSession: \(error.localizedDescription)"
        }
    }

    private func setupEngineIfNeeded() {
        if !isEngineConfigured {
            engine.attach(playerNode)
            engine.connect(playerNode, to: engine.mainMixerNode, format: nil)
            isEngineConfigured = true
        }
        installOutputTapIfNeeded()
    }

    private func installOutputTapIfNeeded() {
        guard !isTapInstalled else { return }
        let mixer = engine.mainMixerNode
        let format = mixer.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { return }

        mixer.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            guard let self = self else { return }
            let frames = Int(buffer.frameLength)
            guard frames > 0 else { return }

            var peak: Float = 0
            var sumSquares: Float = 0
            var sampleCount = 0

            if let channelsData = buffer.floatChannelData {
                let chCount = Int(buffer.format.channelCount)
                for ch in 0..<chCount {
                    let ptr = channelsData[ch]
                    for i in 0..<frames {
                        let s = abs(ptr[i])
                        if s > peak { peak = s }
                        sumSquares += s * s
                    }
                    sampleCount += frames
                }
            }

            let rms = sampleCount > 0 ? sqrt(sumSquares / Float(sampleCount)) : 0
            let peakDB = peak > 0.00001 ? 20.0 * log10(peak) : -96.0
            let rmsDB = rms > 0.00001 ? 20.0 * log10(rms) : -96.0

            DispatchQueue.main.async {
                self.tapSampleRate = buffer.format.sampleRate
                self.tapChannels = Int(buffer.format.channelCount)
                self.tapFrameLength = frames
                self.peakDBFS = peakDB
                self.rmsDBFS = rmsDB
            }
        }
        isTapInstalled = true
    }

    private func removeOutputTap() {
        guard isTapInstalled else { return }
        engine.mainMixerNode.removeTap(onBus: 0)
        isTapInstalled = false
    }

    private func startEngineIfNeeded() {
        configureSession()
        setupEngineIfNeeded()
        guard !engine.isRunning else { return }
        do {
            try engine.start()
        } catch {
            errorMessage = "Ошибка AVAudioEngine: \(error.localizedDescription)"
        }
    }

    func loadAndPlay(track: TrackItem, url: URL) {
        do {
            let file = try AVAudioFile(forReading: url)
            setupEngineIfNeeded()
            scheduleToken = UUID()
            playerNode.stop()

            audioFile = file
            totalFrames = file.length
            fileSampleRate = file.fileFormat.sampleRate
            fileChannels = Int(file.fileFormat.channelCount)
            seekFrameOffset = 0
            duration = fileSampleRate > 0 ? Double(totalFrames) / fileSampleRate : 0
            currentTime = 0

            currentTrack = track
            trackTitle = track.title
            trackArtist = track.artist
            formatBadge = track.fileExtension
            artwork = nil
            errorMessage = nil

            engine.disconnectNodeOutput(playerNode)
            engine.connect(playerNode, to: engine.mainMixerNode, format: file.processingFormat)

            extractArtwork(from: url)
            scheduleFrom(frame: 0)
            startEngineIfNeeded()
            playerNode.play()
            isPlaying = true
            startTimer()
            updateRouteInfo()
            updateNowPlayingInfo()
            startOrUpdateLiveActivity(force: true)
        } catch {
            errorMessage = "Не удалось открыть аудиофайл: \(error.localizedDescription)"
        }
    }

    private func scheduleFrom(frame startFrame: AVAudioFramePosition) {
        guard let file = audioFile else { return }
        let safeStart = max(0, min(startFrame, totalFrames))
        let remaining = totalFrames - safeStart
        guard remaining > 0 else { return }

        let token = UUID()
        scheduleToken = token
        seekFrameOffset = safeStart

        playerNode.scheduleSegment(
            file,
            startingFrame: safeStart,
            frameCount: AVAudioFrameCount(remaining),
            at: nil
        ) { [weak self] in
            DispatchQueue.main.async {
                guard let self = self, self.scheduleToken == token else { return }
                self.playNext(automatic: true)
            }
        }
    }

    private func extractArtwork(from url: URL) {
        let asset = AVURLAsset(url: url)
        Task {
            guard let metadata = try? await asset.load(.commonMetadata) else { return }
            var foundImage: UIImage?
            for item in metadata where item.commonKey == .commonKeyArtwork {
                if let data = try? await item.load(.dataValue), let img = UIImage(data: data) {
                    foundImage = img
                    break
                }
            }
            if let foundImage {
                await MainActor.run {
                    self.artwork = foundImage
                    self.updateNowPlayingInfo()
                }
            }
        }
    }

    func togglePlayback() {
        guard audioFile != nil else { return }
        if isPlaying {
            pause()
        } else {
            play()
        }
    }

    func play() {
        guard audioFile != nil else { return }
        startEngineIfNeeded()
        if currentTime == 0 && seekFrameOffset == 0 {
            scheduleFrom(frame: 0)
        }
        playerNode.play()
        isPlaying = true
        startTimer()
        updateNowPlayingInfo()
        startOrUpdateLiveActivity(force: true)
    }

    func pause() {
        playerNode.pause()
        isPlaying = false
        timer?.invalidate()
        updateNowPlayingInfo()
        startOrUpdateLiveActivity(force: true)
    }

    func seek(to time: TimeInterval) {
        guard let file = audioFile else { return }
        let clampedTime = max(0, min(time, duration))
        let targetFrame = AVAudioFramePosition(clampedTime * file.fileFormat.sampleRate)
        let wasPlaying = isPlaying

        scheduleToken = UUID()
        playerNode.stop()
        currentTime = clampedTime
        scheduleFrom(frame: targetFrame)

        if wasPlaying {
            startEngineIfNeeded()
            playerNode.play()
        }
        updateNowPlayingInfo()
        startOrUpdateLiveActivity(force: true)
    }

    func skip(by seconds: TimeInterval) {
        seek(to: currentTime + seconds)
    }

    private func setupRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.isEnabled = true
        center.pauseCommand.isEnabled = true
        center.togglePlayPauseCommand.isEnabled = true
        center.nextTrackCommand.isEnabled = true
        center.previousTrackCommand.isEnabled = true
        center.changePlaybackPositionCommand.isEnabled = true

        center.playCommand.addTarget { [weak self] _ in
            self?.play()
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            self?.pause()
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            self?.togglePlayback()
            return .success
        }
        center.nextTrackCommand.addTarget { [weak self] _ in
            self?.playNext(automatic: false)
            return .success
        }
        center.previousTrackCommand.addTarget { [weak self] _ in
            self?.playPrevious()
            return .success
        }
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let posEvent = event as? MPChangePlaybackPositionCommandEvent else {
                return .commandFailed
            }
            self?.seek(to: posEvent.positionTime)
            return .success
        }
    }

    private func updateNowPlayingInfo() {
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: trackTitle,
            MPMediaItemPropertyArtist: trackArtist,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0
        ]
        if let artwork {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: artwork.size) { _ in artwork }
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func startOrUpdateLiveActivity(force: Bool) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled, currentTrack != nil else { return }
        let now = Date()
        if !force && now.timeIntervalSince(lastActivityUpdate) < 0.9 {
            return
        }
        lastActivityUpdate = now

        let state = PlaybackActivityAttributes.ContentState(
            title: trackTitle,
            artist: trackArtist,
            formatBadge: formatBadge,
            routeName: routeName,
            isPlaying: isPlaying,
            currentTime: currentTime,
            duration: duration,
            sampleRate: fileSampleRate > 0 ? fileSampleRate : sessionSampleRate,
            peakDBFS: peakDBFS
        )

        let content = ActivityContent(state: state, staleDate: now.addingTimeInterval(30))

        if let activity = currentActivity {
            Task {
                await activity.update(content)
            }
        } else {
            let attributes = PlaybackActivityAttributes(sessionID: UUID().uuidString)
            do {
                currentActivity = try Activity.request(
                    attributes: attributes,
                    content: content,
                    pushType: nil
                )
            } catch {
                currentActivity = nil
            }
        }
    }

    private func endLiveActivity() {
        guard let activity = currentActivity else { return }
        currentActivity = nil
        Task {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }

    @objc private func handleDarwinCommand(_ notification: Notification) {
        guard let command = notification.object as? PlaybackCommand else { return }
        switch command {
        case .togglePlayPause:
            togglePlayback()
        case .skipBackward15:
            skip(by: -15)
        case .skipForward15:
            skip(by: 15)
        case .nextTrack:
            playNext(automatic: false)
        case .previousTrack:
            playPrevious()
        }
    }

    @objc private func handleRouteChange() {
        DispatchQueue.main.async {
            self.updateRouteInfo()
            if self.isPlaying && !self.engine.isRunning {
                self.startEngineIfNeeded()
                self.playerNode.play()
            }
            self.startOrUpdateLiveActivity(force: true)
        }
    }

    @objc private func handleInterruption(_ notification: Notification) {
        guard let info = notification.userInfo,
              let typeValue = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeValue) else { return }
        if type == .began {
            DispatchQueue.main.async {
                self.isPlaying = false
                self.timer?.invalidate()
                self.updateNowPlayingInfo()
                self.startOrUpdateLiveActivity(force: true)
            }
        }
    }

    func updateRouteInfo() {
        let outputs = session.currentRoute.outputs
        if let first = outputs.first {
            routeName = first.portName
            portType = first.portType.rawValue
        } else {
            routeName = "Нет вывода"
            portType = "—"
        }
        sessionSampleRate = session.sampleRate
        sessionChannels = session.outputNumberOfChannels
        ioBufferMs = session.ioBufferDuration * 1000.0
        outputLatencyMs = session.outputLatency * 1000.0
    }

    private func startTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            guard let self = self,
                  self.isPlaying,
                  let nodeTime = self.playerNode.lastRenderTime,
                  let playerTime = self.playerNode.playerTime(forNodeTime: nodeTime),
                  self.fileSampleRate > 0 else { return }

            let renderedFrames = self.seekFrameOffset + playerTime.sampleTime
            let seconds = Double(max(0, min(renderedFrames, self.totalFrames))) / self.fileSampleRate
            self.currentTime = seconds
            self.updateRouteInfo()
            self.startOrUpdateLiveActivity(force: false)
        }
    }
}
