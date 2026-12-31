import SwiftUI
import UIKit
import ExternalAccessory
import CoreBluetooth

struct LibrarySheet: View {
    @ObservedObject var library: TrackLibraryStore
    @ObservedObject var audio: AudioEngineManager
    let onImportTap: () -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var selectedSection: LibrarySection = .tracks
    @State private var trackForPlaylist: TrackItem?
    @State private var showCreatePlaylistAlert = false
    @State private var newPlaylistName = ""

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

                TabView(selection: $selectedSection) {
                    tracksPage
                        .tag(LibrarySection.tracks)

                    artistsPage
                        .tag(LibrarySection.artists)

                    albumsPage
                        .tag(LibrarySection.albums)

                    foldersPage
                        .tag(LibrarySection.folders)

                    playlistsPage
                        .tag(LibrarySection.playlists)
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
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
        Group {
            if library.tracks.isEmpty {
                emptyTracksView
            } else {
                List {
                    ForEach(library.tracks) { track in
                        TrackRowView(
                            track: track,
                            isCurrent: audio.currentTrack?.id == track.id,
                            isFavorite: library.isFavorite(track),
                            onPlay: {
                                audio.playTrack(track, in: library.tracks, contextTitle: "Все треки")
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
                                audio.syncQueue(with: library.tracks)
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
                            Label("Удалить", systemImage: "trash")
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
                            isCurrent: audio.currentTrack?.id == track.id,
                            isFavorite: library.isFavorite(track),
                            deleteLabel: "Убрать",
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
    let isCurrent: Bool
    let isFavorite: Bool
    var deleteLabel: String = "Удалить"
    let onPlay: () -> Void
    let onPlayNext: () -> Void
    let onAddToPlaylist: () -> Void
    let onDelete: () -> Void

    var body: some View {
        Button(action: onPlay) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(track.title)
                        .font(.body.weight(isCurrent ? .bold : .regular))
                        .foregroundStyle(isCurrent ? .pink : .primary)
                        .lineLimit(1)
                    Text("\(track.artist) • \(track.fileExtension) • \(Int(track.sampleRate)) Гц • \(formatBytes(track.fileSizeBytes))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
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
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            Button(action: onPlayNext) {
                Label("Следующим", systemImage: "text.insert")
            }
            .tint(.indigo)
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive, action: onDelete) {
                Label(deleteLabel, systemImage: "trash")
            }
            Button(action: onAddToPlaylist) {
                Label("В плейлист", systemImage: "plus.square.on.square")
            }
            .tint(.pink)
            Button(action: onPlayNext) {
                Label("Следующим", systemImage: "text.insert")
            }
            .tint(.indigo)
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
