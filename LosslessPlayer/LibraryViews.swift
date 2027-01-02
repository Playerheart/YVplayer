import SwiftUI
import UIKit
import AVFoundation
import ExternalAccessory
import CoreBluetooth

private enum TrackSortField: String, CaseIterable, Identifiable {
    case addedAt
    case artist
    case title

    var id: String { rawValue }

    var label: String {
        switch self {
        case .addedAt: return "По времени добавления"
        case .artist: return "По исполнителю"
        case .title: return "По названию"
        }
    }
}

struct LibrarySheet: View {
    @ObservedObject var library: TrackLibraryStore
    @ObservedObject var audio: AudioEngineManager
    let onImportTap: () -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var selectedSection: LibrarySection = .tracks
    @State private var trackForPlaylist: TrackItem?
    @State private var showCreatePlaylistAlert = false
    @State private var newPlaylistName = ""

    @AppStorage("library_sort_field") private var sortFieldRaw: String = TrackSortField.title.rawValue
    @AppStorage("library_sort_ascending") private var sortAscending: Bool = true

    private var sortField: TrackSortField {
        TrackSortField(rawValue: sortFieldRaw) ?? .title
    }

    private var sortedTracks: [TrackItem] {
        library.tracks.sorted { lhs, rhs in
            let result: ComparisonResult
            switch sortField {
            case .addedAt:
                if lhs.addedAt == rhs.addedAt {
                    result = lhs.title.localizedCaseInsensitiveCompare(rhs.title)
                } else {
                    result = lhs.addedAt < rhs.addedAt ? .orderedAscending : .orderedDescending
                }
            case .artist:
                let cmp = lhs.artist.localizedCaseInsensitiveCompare(rhs.artist)
                result = cmp == .orderedSame ? lhs.title.localizedCaseInsensitiveCompare(rhs.title) : cmp
            case .title:
                let cmp = lhs.title.localizedCaseInsensitiveCompare(rhs.title)
                result = cmp == .orderedSame ? lhs.artist.localizedCaseInsensitiveCompare(rhs.artist) : cmp
            }
            return sortAscending ? (result == .orderedAscending) : (result == .orderedDescending)
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                sectionBar
                Divider()
                    .overlay(Color.white.opacity(0.08))

                if let msg = library.lastImportMessage {
                    Text(msg)
                        .font(.footnote)
                        .foregroundStyle(msg.contains("Ошибка") ? Color.red : Color.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                }

                Group {
                    switch selectedSection {
                    case .tracks:
                        tracksPage
                    case .artists:
                        artistsPage
                    case .albums:
                        albumsPage
                    case .folders:
                        foldersPage
                    case .playlists:
                        playlistsPage
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .navigationTitle("Медиатека")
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
                    sortMenu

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
            .sheet(item: $trackForPlaylist) { track in
                AddToPlaylistSheet(library: library, track: track)
            }
            .alert("Новый плейлист", isPresented: $showCreatePlaylistAlert) {
                TextField("Название", text: $newPlaylistName)
                Button("Создать") {
                    library.createPlaylist(name: newPlaylistName)
                    newPlaylistName = ""
                }
                Button("Отмена", role: .cancel) {
                    newPlaylistName = ""
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private var sortMenu: some View {
        Menu {
            ForEach(TrackSortField.allCases) { field in
                Section(field.label) {
                    Button {
                        sortFieldRaw = field.rawValue
                        sortAscending = true
                    } label: {
                        if sortField == field && sortAscending {
                            Label(ascendingTitle(for: field), systemImage: "checkmark")
                        } else {
                            Label(ascendingTitle(for: field), systemImage: "arrow.up")
                        }
                    }

                    Button {
                        sortFieldRaw = field.rawValue
                        sortAscending = false
                    } label: {
                        if sortField == field && !sortAscending {
                            Label(descendingTitle(for: field), systemImage: "checkmark")
                        } else {
                            Label(descendingTitle(for: field), systemImage: "arrow.down")
                        }
                    }
                }
            }
        } label: {
            Label("Сортировка", systemImage: "arrow.up.arrow.down")
        }
    }

    private func ascendingTitle(for field: TrackSortField) -> String {
        switch field {
        case .addedAt: return "Сначала старые"
        case .artist: return "От А до Я"
        case .title: return "От А до Я"
        }
    }

    private func descendingTitle(for field: TrackSortField) -> String {
        switch field {
        case .addedAt: return "Сначала новые"
        case .artist: return "От Я до А"
        case .title: return "От Я до А"
        }
    }

    private var sectionBar: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(LibrarySection.allCases) { section in
                        Button {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                selectedSection = section
                            }
                        } label: {
                            Text(section.rawValue)
                                .font(.subheadline.weight(selectedSection == section ? .semibold : .regular))
                                .foregroundStyle(selectedSection == section ? Color.black : Color.primary)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 7)
                                .background(
                                    Capsule()
                                        .fill(selectedSection == section ? Color.white : Color.white.opacity(0.10))
                                )
                        }
                        .id(section)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            }
            .onChange(of: selectedSection) { _, newValue in
                withAnimation(.easeInOut(duration: 0.2)) {
                    proxy.scrollTo(newValue, anchor: .center)
                }
            }
        }
    }

    private var tracksPage: some View {
        let items = sortedTracks
        return Group {
            if items.isEmpty {
                emptyTracksView
            } else {
                List {
                    ForEach(items) { track in
                        TrackRowView(
                            track: track,
                            fileURL: library.fileURL(for: track),
                            isCurrent: audio.currentTrack?.id == track.id,
                            isFavorite: library.isFavorite(track),
                            onPlay: {
                                audio.playTrack(track, in: items, contextTitle: "Все треки")
                                dismiss()
                            },
                            onPlayNext: {
                                audio.enqueuePlayNext(track)
                                library.lastImportMessage = "Будет следующим: \(track.title)"
                            },
                            onAddToPlaylist: {
                                trackForPlaylist = track
                            },
                            onDelete: {
                                library.deleteTrack(track)
                                audio.syncQueue(with: sortedTracks)
                            }
                        )
                    }
                }
                .listStyle(.plain)
            }
        }
    }

    private var artistsPage: some View {
        Group {
            if library.artists.isEmpty {
                emptyTracksView
            } else {
                List(library.artists, id: \.self) { artist in
                    let groupTracks = library.tracks(forArtist: artist)
                    NavigationLink {
                        TrackCollectionView(
                            title: artist,
                            tracks: groupTracks,
                            library: library,
                            audio: audio,
                            onTrackSelected: { dismiss() }
                        )
                    } label: {
                        HStack {
                            Image(systemName: "music.mic")
                                .foregroundStyle(.pink)
                                .frame(width: 24)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(artist)
                                    .font(.body)
                                    .lineLimit(1)
                                Text("\(groupTracks.count) трек.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .listStyle(.plain)
            }
        }
    }

    private var albumsPage: some View {
        Group {
            if library.albums.isEmpty {
                emptyTracksView
            } else {
                List(library.albums, id: \.self) { album in
                    let groupTracks = library.tracks(forAlbum: album)
                    NavigationLink {
                        TrackCollectionView(
                            title: album,
                            tracks: groupTracks,
                            library: library,
                            audio: audio,
                            onTrackSelected: { dismiss() }
                        )
                    } label: {
                        HStack {
                            Image(systemName: "square.stack")
                                .foregroundStyle(.purple)
                                .frame(width: 24)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(album)
                                    .font(.body)
                                    .lineLimit(1)
                                Text("\(groupTracks.count) трек.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .listStyle(.plain)
            }
        }
    }

    private var foldersPage: some View {
        Group {
            if library.folders.isEmpty {
                emptyTracksView
            } else {
                List(library.folders, id: \.self) { folder in
                    let groupTracks = library.tracks(forFolder: folder)
                    NavigationLink {
                        TrackCollectionView(
                            title: folder,
                            tracks: groupTracks,
                            library: library,
                            audio: audio,
                            onTrackSelected: { dismiss() }
                        )
                    } label: {
                        HStack {
                            Image(systemName: "folder")
                                .foregroundStyle(.cyan)
                                .frame(width: 24)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(folder)
                                    .font(.body)
                                    .lineLimit(1)
                                Text("\(groupTracks.count) трек.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .listStyle(.plain)
            }
        }
    }

    private var playlistsPage: some View {
        List {
            Button {
                showCreatePlaylistAlert = true
            } label: {
                Label("Создать плейлист", systemImage: "plus.circle.fill")
                    .foregroundStyle(.pink)
            }

            ForEach(library.playlists) { playlist in
                let playlistTracks = library.tracks(in: playlist)
                NavigationLink {
                    PlaylistDetailView(
                        playlist: playlist,
                        library: library,
                        audio: audio,
                        onTrackSelected: { dismiss() }
                    )
                } label: {
                    HStack {
                        Image(systemName: playlist.isDefaultFavorites ? "heart.fill" : "music.note.list")
                            .foregroundStyle(playlist.isDefaultFavorites ? .pink : .white)
                            .frame(width: 24)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(playlist.name)
                                .font(.body)
                                .lineLimit(1)
                            Text("\(playlistTracks.count) трек.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    if !playlist.isDefaultFavorites {
                        Button(role: .destructive) {
                            library.deletePlaylist(playlist)
                        } label: {
                            Image(systemName: "trash")
                        }
                    }
                }
            }
        }
        .listStyle(.plain)
    }

    private var emptyTracksView: some View {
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
                .padding(.horizontal, 24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct TrackCollectionView: View {
    let title: String
    let tracks: [TrackItem]
    @ObservedObject var library: TrackLibraryStore
    @ObservedObject var audio: AudioEngineManager
    let onTrackSelected: () -> Void

    @State private var trackForPlaylist: TrackItem?

    var body: some View {
        List {
            ForEach(tracks) { track in
                TrackRowView(
                    track: track,
                    fileURL: library.fileURL(for: track),
                    isCurrent: audio.currentTrack?.id == track.id,
                    isFavorite: library.isFavorite(track),
                    onPlay: {
                        audio.playTrack(track, in: tracks, contextTitle: title)
                        onTrackSelected()
                    },
                    onPlayNext: {
                        audio.enqueuePlayNext(track)
                        library.lastImportMessage = "Будет следующим: \(track.title)"
                    },
                    onAddToPlaylist: {
                        trackForPlaylist = track
                    },
                    onDelete: {
                        library.deleteTrack(track)
                        audio.syncQueue(with: library.tracks)
                    }
                )
            }
        }
        .listStyle(.plain)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $trackForPlaylist) { track in
            AddToPlaylistSheet(library: library, track: track)
        }
    }
}

struct PlaylistDetailView: View {
    let playlist: PlaylistItem
    @ObservedObject var library: TrackLibraryStore
    @ObservedObject var audio: AudioEngineManager
    let onTrackSelected: () -> Void

    @State private var trackForPlaylist: TrackItem?
    @State private var showRenameAlert = false
    @State private var renamedTitle = ""

    private var currentPlaylist: PlaylistItem {
        library.playlists.first(where: { $0.id == playlist.id }) ?? playlist
    }

    private var playlistTracks: [TrackItem] {
        library.tracks(in: currentPlaylist)
    }

    var body: some View {
        Group {
            if playlistTracks.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: currentPlaylist.isDefaultFavorites ? "heart" : "music.note.list")
                        .font(.system(size: 36))
                        .foregroundStyle(.secondary)
                    Text("Плейлист пуст")
                        .font(.headline)
                    Text("Добавьте треки через кнопку «+» в плеере или свайп по треку.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(playlistTracks) { track in
                        TrackRowView(
                            track: track,
                            fileURL: library.fileURL(for: track),
                            isCurrent: audio.currentTrack?.id == track.id,
                            isFavorite: library.isFavorite(track),
                            onPlay: {
                                audio.playTrack(track, in: playlistTracks, contextTitle: currentPlaylist.name)
                                onTrackSelected()
                            },
                            onPlayNext: {
                                audio.enqueuePlayNext(track)
                                library.lastImportMessage = "Будет следующим: \(track.title)"
                            },
                            onAddToPlaylist: {
                                trackForPlaylist = track
                            },
                            onDelete: {
                                library.removeTrack(track, fromPlaylist: currentPlaylist.id)
                            }
                        )
                    }
                }
                .listStyle(.plain)
            }
        }
        .navigationTitle(currentPlaylist.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !currentPlaylist.isDefaultFavorites {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        renamedTitle = currentPlaylist.name
                        showRenameAlert = true
                    } label: {
                        Image(systemName: "pencil")
                    }
                }
            }
        }
        .alert("Переименовать плейлист", isPresented: $showRenameAlert) {
            TextField("Новое название", text: $renamedTitle)
            Button("Сохранить") {
                library.renamePlaylist(currentPlaylist, to: renamedTitle)
            }
            Button("Отмена", role: .cancel) {}
        }
        .sheet(item: $trackForPlaylist) { track in
            AddToPlaylistSheet(library: library, track: track)
        }
    }
}

struct TrackRowView: View {
    let track: TrackItem
    var fileURL: URL? = nil
    let isCurrent: Bool
    let isFavorite: Bool
    let onPlay: () -> Void
    let onPlayNext: () -> Void
    let onAddToPlaylist: () -> Void
    let onDelete: () -> Void

    @State private var detectedCodec: String?

    private var bitrateKbps: Int? {
        guard track.duration > 0, track.fileSizeBytes > 0 else { return nil }
        let bps = (Double(track.fileSizeBytes) * 8.0) / track.duration
        let kbps = Int((bps / 1000.0).rounded())
        return kbps > 0 ? kbps : nil
    }

    private var qualityBadgeText: String {
        let khz: String
        if track.sampleRate > 0 {
            khz = String(format: "%.1fkHz", track.sampleRate / 1000.0)
                .replacingOccurrences(of: ".0kHz", with: "kHz")
        } else {
            khz = "44.1kHz"
        }
        let codec = (detectedCodec ?? track.fileExtension).uppercased()
        var parts = ["\(codec)/\(khz)"]
        if let bitrateKbps {
            parts.append("\(bitrateKbps) kbps")
        }
        return parts.joined(separator: " • ")
    }

    var body: some View {
        Button(action: onPlay) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(track.title)
                        .font(.body.weight(isCurrent ? .bold : .regular))
                        .foregroundStyle(isCurrent ? .pink : .primary)
                        .lineLimit(1)

                    HStack(spacing: 6) {
                        Text(track.artist)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)

                        Text(qualityBadgeText)
                            .font(.system(size: 10, weight: .semibold).monospacedDigit())
                            .foregroundStyle(.primary.opacity(0.88))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Color.secondary.opacity(0.20), in: RoundedRectangle(cornerRadius: 4, style: .continuous))

                        Text(formatBytes(track.fileSizeBytes))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if isFavorite {
                    Image(systemName: "heart.fill")
                        .font(.caption)
                        .foregroundStyle(.pink)
                }
                if isCurrent {
                    Image(systemName: "waveform")
                        .foregroundStyle(.pink)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .task(id: fileURL?.path) {
            guard detectedCodec == nil,
                  let fileURL,
                  fileURL.pathExtension.lowercased() == "m4a" else {
                return
            }
            let asset = AVURLAsset(url: fileURL)
            if let audioTracks = try? await asset.loadTracks(withMediaType: .audio),
               let first = audioTracks.first,
               let descriptions = try? await first.load(.formatDescriptions),
               let desc = descriptions.first {
                let subType = CMFormatDescriptionGetMediaSubType(desc)
                if subType == kAudioFormatAppleLossless {
                    detectedCodec = "ALAC"
                } else if subType == kAudioFormatMPEG4AAC {
                    detectedCodec = "AAC"
                }
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive, action: onDelete) {
                Image(systemName: "trash")
            }
            Button(action: onPlayNext) {
                Image(systemName: "text.line.first.and.arrowtriangle.forward")
            }
            .tint(.indigo)
            Button(action: onAddToPlaylist) {
                Image(systemName: "plus")
            }
            .tint(.pink)
        }
    }

    private func formatBytes(_ bytes: Int64) -> String {
        let mb = Double(bytes) / 1_048_576.0
        return String(format: "%.1f МБ", mb)
    }
}

struct AddToPlaylistSheet: View {
    @ObservedObject var library: TrackLibraryStore
    let track: TrackItem
    @Environment(\.dismiss) private var dismiss

    @State private var showCreateAlert = false
    @State private var newName = ""

    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(track.title)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        Text(track.artist)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Section {
                    Button {
                        showCreateAlert = true
                    } label: {
                        Label("Новый плейлист", systemImage: "plus.circle.fill")
                            .foregroundStyle(.pink)
                    }
                }

                Section("Плейлисты") {
                    ForEach(library.playlists) { playlist in
                        let contains = playlist.trackIDs.contains(track.id)
                        Button {
                            if contains {
                                library.removeTrack(track, fromPlaylist: playlist.id)
                            } else {
                                library.addTrack(track, toPlaylist: playlist.id)
                            }
                        } label: {
                            HStack {
                                Image(systemName: playlist.isDefaultFavorites ? "heart.fill" : "music.note.list")
                                    .foregroundStyle(playlist.isDefaultFavorites ? .pink : .primary)
                                    .frame(width: 24)
                                Text(playlist.name)
                                    .foregroundStyle(.primary)
                                Spacer()
                                Image(systemName: contains ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(contains ? .pink : .secondary)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Добавить в плейлист")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") { dismiss() }
                }
            }
            .alert("Новый плейлист", isPresented: $showCreateAlert) {
                TextField("Название", text: $newName)
                Button("Создать и добавить") {
                    if let created = library.createPlaylist(name: newName) {
                        library.addTrack(track, toPlaylist: created.id)
                    }
                    newName = ""
                }
                Button("Отмена", role: .cancel) {
                    newName = ""
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}

struct DiagnosticsSheet: View {
    @ObservedObject var audio: AudioEngineManager
    @ObservedObject var diagnostics: HardwareDiagnosticsManager
    @Environment(\.dismiss) private var dismiss

    @State private var selectedBufferMs: Double = 0
    @State private var selectedChannels: Int = 0

    private let bufferOptions: [(title: String, value: Double)] = [
        ("Авто", 0),
        ("5 мс", 5),
        ("10 мс", 10),
        ("20 мс", 20),
        ("40 мс", 40),
        ("80 мс", 80)
    ]

    private let channelOptions: [(title: String, value: Int)] = [
        ("Авто", 0),
        ("2 (Стерео)", 2),
        ("4 канала", 4),
        ("6 каналов", 6),
        ("8 каналов", 8)
    ]

    private var estimatedVolumeDB: Double {
        let outputVolume = Double(AVAudioSession.sharedInstance().outputVolume)
        guard outputVolume > 0.001, audio.rmsDBFS > -90 else { return 0 }
        let volumeAttenuationDB = 20.0 * log10(outputVolume)
        let estimatedSPL = 94.0 + Double(audio.rmsDBFS) + volumeAttenuationDB
        return max(0, min(120, estimatedSPL))
    }

    var body: some View {
        NavigationStack {
            List {
                Section("AVAudioSession (выход iOS)") {
                    LabeledContent("Устройство", value: audio.routeName)
                    LabeledContent("Порт", value: audio.portType)
                    LabeledContent("Частота сессии", value: String(format: "%.0f Гц", audio.sessionSampleRate))
                    LabeledContent("Каналы", value: "\(audio.sessionChannels)")
                    LabeledContent("Буфер I/O", value: String(format: "%.2f мс", audio.ioBufferMs))
                    LabeledContent("Задержка вывода", value: String(format: "%.2f мс", audio.outputLatencyMs))
                    LabeledContent("Громкость (расч.)") {
                        Text(String(format: "%.1f дБ", estimatedVolumeDB))
                            .foregroundStyle(estimatedVolumeDB > 80.0 ? Color.red : Color.primary)
                            .monospacedDigit()
                    }
                }

                Section {
                    Toggle("Автосмена частоты под трек", isOn: $audio.autoSampleRateEnabled)
                    Toggle("Обход tap (режим Bit-Perfect)", isOn: $audio.isBitPerfectBypassTapEnabled)

                    Picker("Буфер I/O (запрос)", selection: $selectedBufferMs) {
                        ForEach(bufferOptions, id: \.value) { option in
                            Text(option.title).tag(option.value)
                        }
                    }
                    .onChange(of: selectedBufferMs) { _, newValue in
                        audio.setPreferredIOBufferMs(newValue > 0 ? newValue : nil)
                    }

                    Picker("Каналы (запрос)", selection: $selectedChannels) {
                        ForEach(channelOptions, id: \.value) { option in
                            Text(option.title).tag(option.value)
                        }
                    }
                    .onChange(of: selectedChannels) { _, newValue in
                        audio.setPreferredOutputChannels(newValue > 0 ? newValue : nil)
                    }
                } header: {
                    Text("Управление USB-ЦАП и трактом")
                } footer: {
                    Text("В режиме обхода tap отключается на экране обложки для снижения нагрузки. На экранах визуализатора и спектрограммы tap включается автоматически.")
                }

                Section("Живой PCM-перехват (AVAudioEngine tap)") {
                    LabeledContent("Частота файла", value: String(format: "%.0f Гц / %d кан.", audio.fileSampleRate, audio.fileChannels))
                    if audio.isBitPerfectBypassTapEnabled {
                        LabeledContent("Поток микшера", value: "tap отключён (Bit-Perfect)")
                    } else {
                        LabeledContent("Поток микшера", value: String(format: "%.0f Гц / %d кан.", audio.tapSampleRate, audio.tapChannels))
                        LabeledContent("Размер буфера", value: "\(audio.tapFrameLength) фреймов")
                        LabeledContent("Пик / RMS", value: String(format: "%.1f / %.1f dBFS", audio.peakDBFS, audio.rmsDBFS))
                    }
                }

                Section("MFi-аксессуары (ExternalAccessory)") {
                    if diagnostics.eaAccessories.isEmpty {
                        Text("Нет подключённых MFi-устройств")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(diagnostics.eaAccessories, id: \.connectionID) { acc in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(acc.name.isEmpty ? "Без названия" : acc.name)
                                    .font(.body)
                                Text("\(acc.manufacturer) • \(acc.modelNumber)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                Section("Bluetooth LE (управление ЦАП)") {
                    LabeledContent("Состояние", value: diagnostics.bluetoothStateText)
                    Toggle("Скрывать без имени", isOn: $diagnostics.hideUnnamedBLEDevices)

                    Button {
                        if diagnostics.isScanningBLE {
                            diagnostics.stopBLEScan()
                        } else {
                            diagnostics.startBLEScan()
                        }
                    } label: {
                        HStack {
                            Text(diagnostics.isScanningBLE ? "Остановить скан BLE" : "Запустить скан BLE")
                            Spacer()
                            if diagnostics.isScanningBLE {
                                ProgressView()
                            }
                        }
                    }

                    ForEach(diagnostics.bleDevices) { device in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(device.name)
                                    .font(.subheadline.weight(.medium))
                                    .lineLimit(1)
                                Text(device.isConnectable ? "Подключаемое" : "Только реклама")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text("\(device.rssi) dBm")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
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
