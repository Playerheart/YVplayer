import SwiftUI
import UIKit
import AVFoundation
import AVKit
import MediaPlayer
import ActivityKit
import CoreBluetooth
import ExternalAccessory
import UniformTypeIdentifiers
import Combine

@main
struct LosslessPlayerApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
                .preferredColorScheme(.dark)
        }
    }
}

struct TrackItem: Identifiable, Codable, Equatable {
    let id: UUID
    let fileName: String
    let title: String
    let artist: String
    let fileExtension: String
    let fileSizeBytes: Int64
    let sampleRate: Double
    let channelCount: Int
    let duration: TimeInterval
    let addedAt: Date
}

final class TrackLibraryStore: ObservableObject {
    @Published private(set) var tracks: [TrackItem] = []
    @Published private(set) var isRefreshing = false
    @Published var lastImportMessage: String?

    private let fm = FileManager.default
    private let indexFileName = "library_index.json"
    private let placeholderFileName = "put_audio_here.txt"
    private let supportedExtensions: Set<String> = [
        "flac", "m4a", "wav", "alac", "mp3", "aiff", "aif", "aac", "caf"
    ]

    var documentsDirectory: URL {
        fm.urls(for: .documentDirectory, in: .userDomainMask).first!
    }

    var tracksDirectory: URL {
        let dir = documentsDirectory.appendingPathComponent("Tracks", isDirectory: true)
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    private var indexURL: URL {
        documentsDirectory.appendingPathComponent(indexFileName)
    }

    private var placeholderURL: URL {
        documentsDirectory.appendingPathComponent(placeholderFileName)
    }

    init() {
        ensureSandboxStructure()
        loadIndex()
        Task {
            await rescanSandbox(silent: true)
        }
    }

    private func ensureSandboxStructure() {
        let dir = tracksDirectory
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        if !fm.fileExists(atPath: placeholderURL.path) {
            fm.createFile(atPath: placeholderURL.path, contents: Data(), attributes: nil)
        }
        if !fm.fileExists(atPath: indexURL.path) {
            try? Data("[]".utf8).write(to: indexURL, options: .atomic)
        }
    }

    func fileURL(for track: TrackItem) -> URL {
        tracksDirectory.appendingPathComponent(track.fileName)
    }

    func rescanSandbox(silent: Bool = false) async {
        await MainActor.run {
            self.isRefreshing = true
        }

        ensureSandboxStructure()
        moveRootAudioFilesIntoTracks()

        let existingByName = await MainActor.run {
            Dictionary(uniqueKeysWithValues: self.tracks.map { ($0.fileName, $0) })
        }

        let entries = (try? fm.contentsOfDirectory(
            at: tracksDirectory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        )) ?? []

        var updatedTracks: [TrackItem] = []
        var addedCount = 0

        for url in entries {
            let ext = url.pathExtension.lowercased()
            guard supportedExtensions.contains(ext) else { continue }

            let name = url.lastPathComponent
            if let existing = existingByName[name] {
                updatedTracks.append(existing)
                continue
            }

            let attrs = try? fm.attributesOfItem(atPath: url.path)
            let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
            let audioInfo = inspectAudioFile(at: url)
            let meta = await extractMetadata(from: url)

            let item = TrackItem(
                id: UUID(),
                fileName: name,
                title: meta.title ?? url.deletingPathExtension().lastPathComponent,
                artist: meta.artist ?? "Локальный файл",
                fileExtension: ext.uppercased(),
                fileSizeBytes: size,
                sampleRate: audioInfo.sampleRate,
                channelCount: audioInfo.channels,
                duration: audioInfo.duration,
                addedAt: Date()
            )
            updatedTracks.append(item)
            addedCount += 1
        }

        updatedTracks.sort { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        let snapshot = updatedTracks
        let addedSnapshot = addedCount

        await MainActor.run {
            self.tracks = snapshot
            self.saveIndex()
            self.isRefreshing = false
            if !silent || addedSnapshot > 0 {
                if addedSnapshot > 0 {
                    self.lastImportMessage = "Обновлено: добавлено \(addedSnapshot), всего треков: \(snapshot.count)."
                } else {
                    self.lastImportMessage = "Список обновлён. Треков в песочнице: \(snapshot.count)."
                }
            }
        }
    }

    private func moveRootAudioFilesIntoTracks() {
        let rootEntries = (try? fm.contentsOfDirectory(
            at: documentsDirectory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        )) ?? []

        for url in rootEntries {
            let ext = url.pathExtension.lowercased()
            guard supportedExtensions.contains(ext) else { continue }
            let destination = uniqueDestinationURL(for: url.lastPathComponent)
            try? fm.moveItem(at: url, to: destination)
        }
    }

    func importTracks(from urls: [URL]) async -> [TrackItem] {
        var imported: [TrackItem] = []
        var skipped = 0
        var lastErrorText: String?

        for url in urls {
            let targetURL = uniqueDestinationURL(for: url.lastPathComponent)
            do {
                try copyIntoSandbox(from: url, to: targetURL)
                let attrs = try? fm.attributesOfItem(atPath: targetURL.path)
                let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0

                let audioInfo = inspectAudioFile(at: targetURL)
                let meta = await extractMetadata(from: targetURL)

                let item = TrackItem(
                    id: UUID(),
                    fileName: targetURL.lastPathComponent,
                    title: meta.title ?? targetURL.deletingPathExtension().lastPathComponent,
                    artist: meta.artist ?? "Локальный файл",
                    fileExtension: targetURL.pathExtension.uppercased(),
                    fileSizeBytes: size,
                    sampleRate: audioInfo.sampleRate,
                    channelCount: audioInfo.channels,
                    duration: audioInfo.duration,
                    addedAt: Date()
                )
                imported.append(item)
            } catch {
                skipped += 1
                lastErrorText = "\(url.lastPathComponent): \(error.localizedDescription)"
            }
        }

        let importedSnapshot = imported
        let skippedCount = skipped
        let errorSnapshot = lastErrorText

        await MainActor.run {
            if !importedSnapshot.isEmpty {
                self.tracks.insert(contentsOf: importedSnapshot, at: 0)
                self.tracks.sort { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
                self.saveIndex()
            }
            if importedSnapshot.isEmpty && skippedCount > 0 {
                if let err = errorSnapshot {
                    self.lastImportMessage = "Ошибка импорта (\(skippedCount)): \(err)"
                } else {
                    self.lastImportMessage = "Не удалось скопировать выбранные файлы (\(skippedCount))."
                }
            } else if skippedCount > 0 {
                if let err = errorSnapshot {
                    self.lastImportMessage = "Импортировано: \(importedSnapshot.count), пропущено: \(skippedCount). \(err)"
                } else {
                    self.lastImportMessage = "Импортировано: \(importedSnapshot.count), пропущено: \(skippedCount)."
                }
            } else {
                self.lastImportMessage = "Скопировано в песочницу: \(importedSnapshot.count)."
            }
        }
        return importedSnapshot
    }

    func delete(at offsets: IndexSet) {
        let toRemove = offsets.map { tracks[$0] }
        for item in toRemove {
            let url = fileURL(for: item)
            try? fm.removeItem(at: url)
        }
        tracks.remove(atOffsets: offsets)
        saveIndex()
    }

    private func copyIntoSandbox(from sourceURL: URL, to destinationURL: URL) throws {
        ensureSandboxStructure()
        let accessing = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if accessing {
                sourceURL.stopAccessingSecurityScopedResource()
            }
        }

        if fm.fileExists(atPath: destinationURL.path) {
            try fm.removeItem(at: destinationURL)
        }

        do {
            try fm.copyItem(at: sourceURL, to: destinationURL)
            return
        } catch {
            do {
                try fm.moveItem(at: sourceURL, to: destinationURL)
                return
            } catch {
                let data = try Data(contentsOf: sourceURL, options: .mappedIfSafe)
                try data.write(to: destinationURL, options: .atomic)
            }
        }
    }

    private func uniqueDestinationURL(for originalName: String) -> URL {
        let baseURL = tracksDirectory.appendingPathComponent(originalName)
        if !fm.fileExists(atPath: baseURL.path) {
            return baseURL
        }
        let nameWithoutExt = baseURL.deletingPathExtension().lastPathComponent
        let ext = baseURL.pathExtension
        var counter = 1
        while true {
            let candidateName = ext.isEmpty ? "\(nameWithoutExt)_\(counter)" : "\(nameWithoutExt)_\(counter).\(ext)"
            let candidateURL = tracksDirectory.appendingPathComponent(candidateName)
            if !fm.fileExists(atPath: candidateURL.path) {
                return candidateURL
            }
            counter += 1
        }
    }

    private func inspectAudioFile(at url: URL) -> (sampleRate: Double, channels: Int, duration: TimeInterval) {
        guard let file = try? AVAudioFile(forReading: url) else {
            return (0, 0, 0)
        }
        let sr = file.fileFormat.sampleRate
        let ch = Int(file.fileFormat.channelCount)
        let dur = sr > 0 ? Double(file.length) / sr : 0
        return (sr, ch, dur)
    }

    private func extractMetadata(from url: URL) async -> (title: String?, artist: String?) {
        let asset = AVURLAsset(url: url)
        guard let metadata = try? await asset.load(.commonMetadata) else {
            return (nil, nil)
        }
        var title: String?
        var artist: String?
        for item in metadata {
            guard let key = item.commonKey else { continue }
            if key == .commonKeyTitle {
                title = try? await item.load(.stringValue)
            } else if key == .commonKeyArtist {
                artist = try? await item.load(.stringValue)
            }
        }
        return (title, artist)
    }

    private func loadIndex() {
        guard let data = try? Data(contentsOf: indexURL),
              let decoded = try? JSONDecoder().decode([TrackItem].self, from: data) else {
            return
        }
        tracks = decoded.filter { fm.fileExists(atPath: fileURL(for: $0).path) }
    }

    private func saveIndex() {
        guard let data = try? JSONEncoder().encode(tracks) else { return }
        try? data.write(to: indexURL, options: .atomic)
    }
}

struct DocumentPickerView: UIViewControllerRepresentable {
    let contentTypes: [UTType]
    let onPick: ([URL]) -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick, onCancel: onCancel)
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: contentTypes, asCopy: true)
        picker.allowsMultipleSelection = true
        picker.shouldShowFileExtensions = true
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: ([URL]) -> Void
        let onCancel: () -> Void

        init(onPick: @escaping ([URL]) -> Void, onCancel: @escaping () -> Void) {
            self.onPick = onPick
            self.onCancel = onCancel
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            onPick(urls)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onCancel()
        }
    }
}

struct BLEDeviceRecord: Identifiable, Equatable {
    let id: UUID
    let name: String
    let rssi: Int
    let serviceUUIDs: [String]
    let manufacturerDataHex: String
    let isConnectable: Bool
    let lastSeen: Date
}

final class HardwareDiagnosticsManager: NSObject, ObservableObject, CBCentralManagerDelegate {
    @Published var bluetoothStateText = "Инициализация..."
    @Published var isScanningBLE = false
    @Published var bleDevices: [BLEDeviceRecord] = []
    @Published var eaAccessories: [EAAccessory] = []

    private var centralManager: CBCentralManager?

    override init() {
        super.init()
        refreshExternalAccessories()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleEABusChange),
            name: .EAAccessoryDidConnect,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleEABusChange),
            name: .EAAccessoryDidDisconnect,
            object: nil
        )
        EAAccessoryManager.shared().registerForLocalNotifications()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        EAAccessoryManager.shared().unregisterForLocalNotifications()
        centralManager?.stopScan()
    }

    func startBLEScan() {
        if centralManager == nil {
            centralManager = CBCentralManager(delegate: self, queue: .main)
            return
        }
        guard let cm = centralManager, cm.state == .poweredOn else {
            bluetoothStateText = stateDescription(centralManager?.state ?? .unknown)
            return
        }
        bleDevices.removeAll()
        cm.scanForPeripherals(
            withServices: nil,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
        )
        isScanningBLE = true
    }

    func stopBLEScan() {
        centralManager?.stopScan()
        isScanningBLE = false
    }

    func refreshExternalAccessories() {
        eaAccessories = EAAccessoryManager.shared().connectedAccessories
    }

    @objc private func handleEABusChange() {
        DispatchQueue.main.async {
            self.refreshExternalAccessories()
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        bluetoothStateText = stateDescription(central.state)
        if central.state == .poweredOn {
            startBLEScan()
        } else {
            isScanningBLE = false
        }
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let localName = (advertisementData[CBAdvertisementDataLocalNameKey] as? String)
            ?? peripheral.name
            ?? "Без имени"
        let services = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID])?
            .map { $0.uuidString } ?? []
        let mfgHex: String
        if let mfgData = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data {
            mfgHex = mfgData.map { String(format: "%02X", $0) }.joined(separator: " ")
        } else {
            mfgHex = "скрыто / отсутствует"
        }
        let connectable = (advertisementData[CBAdvertisementDataIsConnectable] as? NSNumber)?.boolValue ?? false

        let record = BLEDeviceRecord(
            id: peripheral.identifier,
            name: localName,
            rssi: RSSI.intValue,
            serviceUUIDs: services,
            manufacturerDataHex: mfgHex,
            isConnectable: connectable,
            lastSeen: Date()
        )

        if let idx = bleDevices.firstIndex(where: { $0.id == peripheral.identifier }) {
            bleDevices[idx] = record
        } else {
            bleDevices.append(record)
        }
        bleDevices.sort { $0.rssi > $1.rssi }
    }

    private func stateDescription(_ state: CBManagerState) -> String {
        switch state {
        case .poweredOn: return "Включён (доступ открыт)"
        case .poweredOff: return "Bluetooth выключен"
        case .unauthorized: return "Нет разрешения Bluetooth"
        case .unsupported: return "Не поддерживается"
        case .resetting: return "Перезапуск стека"
        case .unknown: return "Неизвестно"
        @unknown default: return "Неизвестное состояние"
        }
    }
}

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

    var onNextTrack: (() -> Void)?
    var onPreviousTrack: (() -> Void)?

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
                self.isPlaying = false
                self.currentTime = 0
                self.seekFrameOffset = 0
                self.timer?.invalidate()
                self.updateNowPlayingInfo()
                self.startOrUpdateLiveActivity(force: true)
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
            self?.onNextTrack?()
            return .success
        }
        center.previousTrackCommand.addTarget { [weak self] _ in
            self?.onPreviousTrack?()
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
            onNextTrack?()
        case .previousTrack:
            onPreviousTrack?()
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

struct RoutePickerView: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.activeTintColor = .white
        picker.tintColor = UIColor.white.withAlphaComponent(0.75)
        picker.prioritizesVideoDevices = false
        return picker
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

struct SystemVolumeSlider: UIViewRepresentable {
    func makeUIView(context: Context) -> MPVolumeView {
        let volumeView = MPVolumeView(frame: .zero)
        volumeView.showsVolumeSlider = true
        volumeView.tintColor = .white
        for subview in volumeView.subviews {
            if let slider = subview as? UISlider {
                slider.minimumTrackTintColor = .white
                slider.maximumTrackTintColor = UIColor.white.withAlphaComponent(0.28)
            }
        }
        return volumeView
    }

    func updateUIView(_ uiView: MPVolumeView, context: Context) {}
}

struct AmbientBackgroundView: View {
    let artwork: UIImage?

    var body: some View {
        ZStack {
            if let artwork {
                Image(uiImage: artwork)
                    .resizable()
                    .scaledToFill()
                    .ignoresSafeArea()
                    .blur(radius: 75)
                    .scaleEffect(1.3)
                    .overlay(Color.black.opacity(0.40))
            } else {
                LinearGradient(
                    colors: [
                        Color(red: 0.22, green: 0.12, blue: 0.30),
                        Color(red: 0.08, green: 0.08, blue: 0.13),
                        Color.black
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                .ignoresSafeArea()
            }
        }
        .animation(.easeInOut(duration: 0.45), value: artwork)
    }
}

struct LibrarySheet: View {
    @ObservedObject var library: TrackLibraryStore
    @ObservedObject var audio: AudioEngineManager
    let onImportTap: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if let msg = library.lastImportMessage {
                    Section {
                        Text(msg)
                            .font(.footnote)
                            .foregroundStyle(msg.contains("Ошибка") ? Color.red : Color.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                if library.tracks.isEmpty {
                    Section {
                        VStack(spacing: 12) {
                            Image(systemName: "music.note.list")
                                .font(.system(size: 36))
                                .foregroundStyle(.secondary)
                            Text("В песочнице пока нет треков")
                                .font(.headline)
                            Text("Нажмите кнопку обновления, если вы добавили файлы в папку Tracks вручную, или «Импорт» для выбора из «Файлов».")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 20)
                    }
                } else {
                    Section("Библиотека (\(library.tracks.count))") {
                        ForEach(library.tracks) { track in
                            Button {
                                audio.loadAndPlay(track: track, url: library.fileURL(for: track))
                                dismiss()
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(track.title)
                                            .font(.body.weight(audio.currentTrack?.id == track.id ? .bold : .regular))
                                            .foregroundStyle(audio.currentTrack?.id == track.id ? .pink : .primary)
                                            .lineLimit(1)
                                        Text("\(track.fileExtension) • \(Int(track.sampleRate)) Гц • \(track.channelCount) кан. • \(formatBytes(track.fileSizeBytes))")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if audio.currentTrack?.id == track.id {
                                        Image(systemName: "waveform")
                                            .foregroundStyle(.pink)
                                    }
                                }
                            }
                        }
                        .onDelete(perform: library.delete)
                    }
                }
            }
            .navigationTitle("Треки")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                Task {
                    await library.rescanSandbox(silent: true)
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Закрыть") { dismiss() }
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    Button {
                        Task {
                            await library.rescanSandbox(silent: false)
                        }
                    } label: {
                        if library.isRefreshing {
                            ProgressView()
                        } else {
                            Label("Обновить", systemImage: "arrow.clockwise")
                        }
                    }
                    .disabled(library.isRefreshing)

                    Button {
                        onImportTap()
                    } label: {
                        Label("Импорт", systemImage: "folder.badge.plus")
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func formatBytes(_ bytes: Int64) -> String {
        let mb = Double(bytes) / 1_048_576.0
        return String(format: "%.1f МБ", mb)
    }
}

struct DiagnosticsSheet: View {
    @ObservedObject var audio: AudioEngineManager
    @ObservedObject var diagnostics: HardwareDiagnosticsManager
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 14) {
                        if let icon = UIImage(named: "AppIcon") {
                            Image(uiImage: icon)
                                .resizable()
                                .frame(width: 52, height: 52)
                                .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                        } else {
                            Image(systemName: "waveform.path.ecg")
                                .font(.title)
                                .foregroundStyle(.pink)
                                .frame(width: 52, height: 52)
                                .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 11))
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Lossless Route Diagnostics")
                                .font(.headline)
                            Text("AirPods Pro 3 & iPhone Air / 5GHz Research")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                }

                Section("AVAudioSession (выход iOS)") {
                    LabeledContent("Устройство", value: audio.routeName)
                    LabeledContent("Порт", value: audio.portType)
                    LabeledContent("Частота сессии", value: String(format: "%.0f Гц", audio.sessionSampleRate))
                    LabeledContent("Каналы", value: "\(audio.sessionChannels)")
                    LabeledContent("Буфер I/O", value: String(format: "%.2f мс", audio.ioBufferMs))
                    LabeledContent("Задержка вывода", value: String(format: "%.2f мс", audio.outputLatencyMs))
                }

                Section("Живой PCM-перехват (AVAudioEngine tap)") {
                    LabeledContent("Частота файла", value: String(format: "%.0f Гц / %d кан.", audio.fileSampleRate, audio.fileChannels))
                    LabeledContent("Поток микшера", value: String(format: "%.0f Гц / %d кан.", audio.tapSampleRate, audio.tapChannels))
                    LabeledContent("Размер буфера", value: "\(audio.tapFrameLength) фреймов")
                    LabeledContent("Пик / RMS", value: String(format: "%.1f / %.1f dBFS", audio.peakDBFS, audio.rmsDBFS))
                }

                Section("ExternalAccessory (iAP2 / MFi)") {
                    LabeledContent("Найдено аксессуаров", value: "\(diagnostics.eaAccessories.count)")
                    if diagnostics.eaAccessories.isEmpty {
                        Text("Открытые MFi-аксессуары не обнаружены. AirPods не экспортируют iAP2 в ExternalAccessory.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(diagnostics.eaAccessories, id: \.connectionID) { acc in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(acc.name.isEmpty ? "Без имени" : acc.name)
                                    .font(.subheadline.weight(.medium))
                                Text("Протоколы: \(acc.protocolStrings.joined(separator: ", "))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    Button("Обновить EAAccessoryManager") {
                        diagnostics.refreshExternalAccessories()
                    }
                }

                Section("CoreBluetooth (BLE-сканер)") {
                    LabeledContent("Статус", value: diagnostics.bluetoothStateText)
                    Button(diagnostics.isScanningBLE ? "Остановить сканирование" : "Сканировать BLE") {
                        if diagnostics.isScanningBLE {
                            diagnostics.stopBLEScan()
                        } else {
                            diagnostics.startBLEScan()
                        }
                    }
                    ForEach(diagnostics.bleDevices.prefix(15)) { dev in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(dev.name)
                                    .font(.subheadline.weight(.medium))
                                Spacer()
                                Text("\(dev.rssi) dBm")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            if !dev.serviceUUIDs.isEmpty {
                                Text("Сервисы: \(dev.serviceUUIDs.joined(separator: ", "))")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Text("Mfg: \(dev.manufacturerDataHex)")
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                }
            }
            .navigationTitle("Диагностика")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") { dismiss() }
                }
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }
}

struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var library = TrackLibraryStore()
    @StateObject private var audio = AudioEngineManager()
    @StateObject private var diagnostics = HardwareDiagnosticsManager()

    @State private var showImporter = false
    @State private var pendingImportAfterSheet = false
    @State private var showLibrarySheet = false
    @State private var showDiagnosticsSheet = false
    @State private var isDraggingSlider = false
    @State private var dragValue: TimeInterval = 0

    private var importContentTypes: [UTType] {
        var types: [UTType] = [.audio]
        for ext in ["flac", "m4a", "wav", "alac", "mp3", "aiff", "aif", "aac", "caf"] {
            if let type = UTType(filenameExtension: ext) {
                types.append(type)
            }
        }
        return types
    }

    var body: some View {
        ZStack {
            AmbientBackgroundView(artwork: audio.artwork)

            VStack(spacing: 0) {
                Capsule()
                    .fill(Color.white.opacity(0.32))
                    .frame(width: 38, height: 5)
                    .padding(.top, 10)
                    .padding(.bottom, 18)

                Spacer(minLength: 8)

                artworkCard
                    .padding(.horizontal, 28)

                Spacer(minLength: 24)

                VStack(spacing: 22) {
                    trackHeader
                    progressSection
                    transportControls
                    volumeSection
                    bottomBar
                }
                .padding(.horizontal, 28)
                .padding(.bottom, 22)
            }
        }
        .onAppear {
            audio.onNextTrack = { selectAdjacentTrack(offset: 1) }
            audio.onPreviousTrack = { selectAdjacentTrack(offset: -1) }
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active {
                Task {
                    await library.rescanSandbox(silent: true)
                }
            }
        }
        .sheet(isPresented: $showImporter) {
            DocumentPickerView(
                contentTypes: importContentTypes,
                onPick: { urls in
                    showImporter = false
                    guard !urls.isEmpty else { return }
                    Task {
                        let added = await library.importTracks(from: urls)
                        if audio.currentTrack == nil, let first = added.first {
                            await MainActor.run {
                                audio.loadAndPlay(track: first, url: library.fileURL(for: first))
                            }
                        }
                    }
                },
                onCancel: {
                    showImporter = false
                }
            )
            .ignoresSafeArea()
        }
        .sheet(isPresented: $showLibrarySheet, onDismiss: {
            if pendingImportAfterSheet {
                pendingImportAfterSheet = false
                showImporter = true
            }
        }) {
            LibrarySheet(
                library: library,
                audio: audio,
                onImportTap: {
                    pendingImportAfterSheet = true
                    showLibrarySheet = false
                }
            )
        }
        .sheet(isPresented: $showDiagnosticsSheet) {
            DiagnosticsSheet(audio: audio, diagnostics: diagnostics)
        }
    }

    private func selectAdjacentTrack(offset: Int) {
        guard !library.tracks.isEmpty else { return }
        guard let current = audio.currentTrack,
              let idx = library.tracks.firstIndex(of: current) else {
            let first = library.tracks[0]
            audio.loadAndPlay(track: first, url: library.fileURL(for: first))
            return
        }
        let nextIdx = (idx + offset + library.tracks.count) % library.tracks.count
        let target = library.tracks[nextIdx]
        audio.loadAndPlay(track: target, url: library.fileURL(for: target))
    }

    private var artworkCard: some View {
        Group {
            if let artwork = audio.artwork {
                Image(uiImage: artwork)
                    .resizable()
                    .aspectRatio(1, contentMode: .fit)
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [Color(red: 0.16, green: 0.10, blue: 0.26), Color(red: 0.06, green: 0.05, blue: 0.10)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )

                    if let appIcon = UIImage(named: "AppIcon") {
                        Image(uiImage: appIcon)
                            .resizable()
                            .aspectRatio(1, contentMode: .fit)
                    } else {
                        VStack(spacing: 16) {
                            Image(systemName: "waveform.circle.fill")
                                .font(.system(size: 74, weight: .thin))
                                .foregroundStyle(
                                    LinearGradient(
                                        colors: [.pink, .purple, .cyan],
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing
                                    )
                                )
                            Text("LOSSLESS ROUTE")
                                .font(.caption.weight(.bold).monospaced())
                                .foregroundStyle(.white.opacity(0.45))
                                .tracking(3)
                            Text("5 GHz • CoreAudio Engine")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.green.opacity(0.65))
                        }
                    }
                }
                .aspectRatio(1, contentMode: .fit)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .shadow(color: .black.opacity(audio.isPlaying ? 0.50 : 0.25), radius: audio.isPlaying ? 26 : 12, y: 12)
        .scaleEffect(audio.isPlaying ? 1.0 : 0.86)
        .animation(.spring(response: 0.42, dampingFraction: 0.72), value: audio.isPlaying)
    }

    private var trackHeader: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(audio.trackTitle)
                    .font(.title3.weight(.bold))
                    .foregroundStyle(.white)
                    .lineLimit(1)

                Text(audio.trackArtist)
                    .font(.title3.weight(.regular))
                    .foregroundStyle(Color.white.opacity(0.68))
                    .lineLimit(1)

                if let error = audio.errorMessage {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red.opacity(0.95))
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let importMessage = library.lastImportMessage {
                    Text(importMessage)
                        .font(.caption)
                        .foregroundStyle(importMessage.contains("Ошибка") ? Color.red.opacity(0.95) : Color.white.opacity(0.75))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Spacer()

            Button {
                showImporter = true
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 32, height: 32)
                    .background(Color.white.opacity(0.18), in: Circle())
            }
            .accessibilityLabel("Импортировать файлы")
        }
    }

    private var progressSection: some View {
        VStack(spacing: 8) {
            Slider(
                value: Binding(
                    get: { isDraggingSlider ? dragValue : audio.currentTime },
                    set: { dragValue = $0 }
                ),
                in: 0...max(audio.duration, 1),
                onEditingChanged: { editing in
                    isDraggingSlider = editing
                    if !editing {
                        audio.seek(to: dragValue)
                    }
                }
            )
            .tint(.white)
            .disabled(audio.duration == 0)

            HStack {
                Text(formatTime(isDraggingSlider ? dragValue : audio.currentTime))
                Spacer()
                if audio.formatBadge != "—" {
                    HStack(spacing: 4) {
                        Image(systemName: "waveform")
                            .font(.system(size: 9))
                        Text(audio.formatBadge)
                    }
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.85))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 4))
                }
                Spacer()
                Text("-" + formatTime(max(audio.duration - (isDraggingSlider ? dragValue : audio.currentTime), 0)))
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(Color.white.opacity(0.60))
        }
    }

    private var transportControls: some View {
        HStack(spacing: 48) {
            Button {
                audio.skip(by: -15)
            } label: {
                Image(systemName: "gobackward.15")
                    .font(.system(size: 32, weight: .medium))
                    .foregroundStyle(.white)
            }
            .disabled(audio.duration == 0)

            Button {
                audio.togglePlayback()
            } label: {
                Image(systemName: audio.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 46))
                    .foregroundStyle(.white)
                    .frame(width: 56, height: 56)
            }
            .disabled(audio.duration == 0)

            Button {
                audio.skip(by: 15)
            } label: {
                Image(systemName: "goforward.15")
                    .font(.system(size: 32, weight: .medium))
                    .foregroundStyle(.white)
            }
            .disabled(audio.duration == 0)
        }
        .padding(.vertical, 4)
    }

    private var volumeSection: some View {
        HStack(spacing: 12) {
            Image(systemName: "speaker.fill")
                .font(.caption)
                .foregroundStyle(Color.white.opacity(0.60))

            SystemVolumeSlider()
                .frame(height: 28)

            Image(systemName: "speaker.wave.3.fill")
                .font(.caption)
                .foregroundStyle(Color.white.opacity(0.60))
        }
    }

    private var bottomBar: some View {
        HStack {
            Button {
                showLibrarySheet = true
            } label: {
                Image(systemName: "list.bullet")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.75))
                    .frame(width: 44, height: 44)
            }

            Spacer()

            VStack(spacing: 2) {
                RoutePickerView()
                    .frame(width: 34, height: 34)
                Text(audio.routeName)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(Color.white.opacity(0.68))
                    .lineLimit(1)
            }

            Spacer()

            Button {
                showDiagnosticsSheet = true
            } label: {
                Image(systemName: "waveform.path.ecg")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.75))
                    .frame(width: 44, height: 44)
            }
        }
    }

    private func formatTime(_ seconds: TimeInterval) -> String {
        let total = Int(max(seconds, 0))
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}
