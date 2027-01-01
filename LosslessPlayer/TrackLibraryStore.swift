import Foundation
import AVFoundation
import Combine

final class TrackLibraryStore: ObservableObject {
    @Published private(set) var tracks: [TrackItem] = []
    @Published private(set) var playlists: [PlaylistItem] = []
    @Published private(set) var isRefreshing = false
    @Published var lastImportMessage: String?

    private let fm = FileManager.default
    private let indexFileName = "library_index.json"
    private let playlistsFileName = "playlists.json"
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

    private var playlistsURL: URL {
        documentsDirectory.appendingPathComponent(playlistsFileName)
    }

    private var placeholderURL: URL {
        documentsDirectory.appendingPathComponent(placeholderFileName)
    }

    init() {
        ensureSandboxStructure()
        loadIndex()
        loadPlaylists()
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
        if !fm.fileExists(atPath: playlistsURL.path) {
            let defaults = [PlaylistItem.makeFavorites()]
            if let data = try? JSONEncoder().encode(defaults) {
                try? data.write(to: playlistsURL, options: .atomic)
            }
        }
    }

    func fileURL(for track: TrackItem) -> URL {
        tracksDirectory.appendingPathComponent(track.relativePath)
    }

    var artists: [String] {
        Array(Set(tracks.map { $0.artist })).sorted {
            $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
        }
    }

    var albums: [String] {
        Array(Set(tracks.map { $0.album })).sorted {
            $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
        }
    }

    var folders: [String] {
        Array(Set(tracks.map { $0.displayFolder })).sorted {
            $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
        }
    }

    func tracks(forArtist artist: String) -> [TrackItem] {
        tracks.filter { $0.artist == artist }
    }

    func tracks(forAlbum album: String) -> [TrackItem] {
        tracks.filter { $0.album == album }
    }

    func tracks(forFolder folder: String) -> [TrackItem] {
        tracks.filter { $0.displayFolder == folder }
    }

    func tracks(in playlist: PlaylistItem) -> [TrackItem] {
        let byID = Dictionary(uniqueKeysWithValues: tracks.map { ($0.id, $0) })
        return playlist.trackIDs.compactMap { byID[$0] }
    }

    func isFavorite(_ track: TrackItem) -> Bool {
        playlists.first(where: { $0.isDefaultFavorites })?.trackIDs.contains(track.id) ?? false
    }

    func toggleFavorite(_ track: TrackItem) {
        ensureFavoritesPlaylist()
        guard let idx = playlists.firstIndex(where: { $0.isDefaultFavorites }) else { return }
        if let existing = playlists[idx].trackIDs.firstIndex(of: track.id) {
            playlists[idx].trackIDs.remove(at: existing)
        } else {
            playlists[idx].trackIDs.append(track.id)
        }
        savePlaylists()
    }

    @discardableResult
    func createPlaylist(name: String) -> PlaylistItem? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let item = PlaylistItem(id: UUID(), name: trimmed, trackIDs: [], createdAt: Date())
        playlists.append(item)
        savePlaylists()
        return item
    }

    func renamePlaylist(_ playlist: PlaylistItem, to newName: String) {
        guard !playlist.isDefaultFavorites else { return }
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let idx = playlists.firstIndex(where: { $0.id == playlist.id }) else { return }
        playlists[idx].name = trimmed
        savePlaylists()
    }

    func deletePlaylist(_ playlist: PlaylistItem) {
        guard !playlist.isDefaultFavorites else { return }
        playlists.removeAll { $0.id == playlist.id }
        savePlaylists()
    }

    func addTrack(_ track: TrackItem, toPlaylist playlistID: UUID) {
        guard let idx = playlists.firstIndex(where: { $0.id == playlistID }) else { return }
        guard !playlists[idx].trackIDs.contains(track.id) else { return }
        playlists[idx].trackIDs.append(track.id)
        savePlaylists()
        lastImportMessage = "Добавлено в «\(playlists[idx].name)»: \(track.title)"
    }

    func removeTrack(_ track: TrackItem, fromPlaylist playlistID: UUID) {
        guard let idx = playlists.firstIndex(where: { $0.id == playlistID }) else { return }
        playlists[idx].trackIDs.removeAll { $0 == track.id }
        savePlaylists()
    }

    private func collectAudioURLs(in directory: URL) -> [URL] {
        var foundURLs: [URL] = []
        guard let enumerator = fm.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return foundURLs
        }
        for case let url as URL in enumerator {
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey])
            guard values?.isRegularFile == true else { continue }
            let ext = url.pathExtension.lowercased()
            if supportedExtensions.contains(ext) {
                foundURLs.append(url)
            }
        }
        return foundURLs
    }

    func rescanSandbox(silent: Bool = false) async {
        await MainActor.run {
            self.isRefreshing = true
        }

        ensureSandboxStructure()
        moveRootAudioFilesIntoTracks()

        let existingByPath = await MainActor.run {
            Dictionary(uniqueKeysWithValues: self.tracks.map { ($0.relativePath, $0) })
        }

        let basePath = tracksDirectory.standardizedFileURL.path
        let foundURLs = collectAudioURLs(in: tracksDirectory)

        var updatedTracks: [TrackItem] = []
        var addedCount = 0

        for url in foundURLs {
            let fullPath = url.standardizedFileURL.path
            let relPath: String
            if fullPath.hasPrefix(basePath + "/") {
                relPath = String(fullPath.dropFirst(basePath.count + 1))
            } else {
                relPath = url.lastPathComponent
            }

            let attrs = try? fm.attributesOfItem(atPath: url.path)
            let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0

            if let existing = existingByPath[relPath],
               existing.fileSizeBytes == size,
               existing.duration > 0,
               existing.album != "Неизвестный альбом",
               existing.artist != "Локальный файл" {
                updatedTracks.append(existing)
                continue
            }

            let folder = (relPath as NSString).deletingLastPathComponent
            let audioInfo = inspectAudioFile(at: url)
            let meta = await extractMetadata(from: url)

            let existingID = existingByPath[relPath]?.id ?? UUID()
            let existingAddedAt = existingByPath[relPath]?.addedAt ?? Date()

            let item = TrackItem(
                id: existingID,
                fileName: url.lastPathComponent,
                relativePath: relPath,
                folderPath: folder,
                title: meta.title ?? url.deletingPathExtension().lastPathComponent,
                artist: meta.artist ?? "Локальный файл",
                album: meta.album ?? "Неизвестный альбом",
                fileExtension: url.pathExtension.uppercased(),
                fileSizeBytes: size,
                sampleRate: audioInfo.sampleRate,
                channelCount: audioInfo.channels,
                duration: audioInfo.duration,
                addedAt: existingAddedAt
            )
            updatedTracks.append(item)
            if existingByPath[relPath] == nil {
                addedCount += 1
            }
        }

        updatedTracks.sort { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        let snapshot = updatedTracks
        let addedSnapshot = addedCount

        await MainActor.run {
            self.tracks = snapshot
            self.pruneMissingTrackIDsFromPlaylists()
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
                    relativePath: targetURL.lastPathComponent,
                    folderPath: "",
                    title: meta.title ?? targetURL.deletingPathExtension().lastPathComponent,
                    artist: meta.artist ?? "Локальный файл",
                    album: meta.album ?? "Неизвестный альбом",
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

    func deleteTrack(_ track: TrackItem) {
        let url = fileURL(for: track)
        try? fm.removeItem(at: url)
        tracks.removeAll { $0.id == track.id }
        for i in playlists.indices {
            playlists[i].trackIDs.removeAll { $0 == track.id }
        }
        saveIndex()
        savePlaylists()
    }

    func delete(at offsets: IndexSet) {
        let toRemove = offsets.map { tracks[$0] }
        for item in toRemove {
            deleteTrack(item)
        }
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

    private func extractMetadata(from url: URL) async -> (title: String?, artist: String?, album: String?) {
        let asset = AVURLAsset(url: url)
        guard let metadata = try? await asset.load(.commonMetadata) else {
            return (nil, nil, nil)
        }
        var title: String?
        var artist: String?
        var album: String?
        for item in metadata {
            if item.commonKey == .commonKeyTitle || item.identifier == .commonIdentifierTitle {
                let value = (try? await item.load(.stringValue))?.trimmingCharacters(in: .whitespacesAndNewlines)
                if let value, !value.isEmpty { title = value }
            } else if item.commonKey == .commonKeyArtist || item.identifier == .commonIdentifierArtist {
                let value = (try? await item.load(.stringValue))?.trimmingCharacters(in: .whitespacesAndNewlines)
                if let value, !value.isEmpty { artist = value }
            } else if item.commonKey == .commonKeyAlbumName || item.identifier == .commonIdentifierAlbumName {
                let value = (try? await item.load(.stringValue))?.trimmingCharacters(in: .whitespacesAndNewlines)
                if let value, !value.isEmpty { album = value }
            }
        }
        return (title, artist, album)
    }

    private func ensureFavoritesPlaylist() {
        if !playlists.contains(where: { $0.isDefaultFavorites }) {
            playlists.insert(PlaylistItem.makeFavorites(), at: 0)
        }
    }

    private func pruneMissingTrackIDsFromPlaylists() {
        let validIDs = Set(tracks.map { $0.id })
        var changed = false
        for i in playlists.indices {
            let filtered = playlists[i].trackIDs.filter { validIDs.contains($0) }
            if filtered.count != playlists[i].trackIDs.count {
                playlists[i].trackIDs = filtered
                changed = true
            }
        }
        if changed {
            savePlaylists()
        }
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

    private func loadPlaylists() {
        if let data = try? Data(contentsOf: playlistsURL),
           let decoded = try? JSONDecoder().decode([PlaylistItem].self, from: data) {
            playlists = decoded
        } else {
            playlists = []
        }
        ensureFavoritesPlaylist()
        savePlaylists()
    }

    private func savePlaylists() {
        ensureFavoritesPlaylist()
        guard let data = try? JSONEncoder().encode(playlists) else { return }
        try? data.write(to: playlistsURL, options: .atomic)
    }
}
