import SwiftUI
import UIKit
import UniformTypeIdentifiers
import Combine

@MainActor
private final class DownloadsSheetState: ObservableObject {
    static let shared = DownloadsSheetState()

    @Published var selectedTab: ExtensionsAndDownloadsSheet.SheetTab = .search
    @Published var selectedSort: ExtensionsAndDownloadsSheet.SearchSortMode = .songs
    @Published var searchQuery = ""
    @Published var searchResults: [RemoteTrackCandidate] = []

    private init() {}
}

struct ExtensionsAndDownloadsSheet: View {
    @ObservedObject var store: ExtensionStore
    @ObservedObject var runtime: ExtensionRuntime
    @ObservedObject var library: TrackLibraryStore
    let tracksDirectory: URL
    let onTrackDownloaded: (URL) async -> Void

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var uiState = DownloadsSheetState.shared

    @State private var showFileImporter = false
    @State private var showRegistrySettings = false
    @State private var localAlertMessage: String?
    @State private var isVerifying = false

    @State private var editingSettingsExtension: InstalledExtension?
    @State private var draftEndpoint = ""
    @State private var draftApiKey = ""

    @State private var pendingDuplicate: DuplicatePromptContext?
    @State private var duplicateCountdown = 10
    @State private var duplicateTimerTask: Task<Void, Never>?

    @State private var qualityPromptCandidate: RemoteTrackCandidate?
    @State private var selectedSourceExtensionID: String?
    @State private var inspectedErrorInfo: DownloadFailureInfo?

    fileprivate enum SheetTab: String, CaseIterable, Identifiable {
        case search = "Поиск"
        case installed = "Установленные"
        case registry = "Реестр"

        var id: String { rawValue }
    }

    fileprivate enum SearchSortMode: String, CaseIterable, Identifiable {
        case songs = "Песни"
        case albums = "Альбомы"
        case year = "По году"

        var id: String { rawValue }
    }

    private struct AlbumGroup: Identifiable {
        let id: String
        let title: String
        let artist: String
        let year: Int?
        let tracks: [RemoteTrackCandidate]
    }

    private struct DuplicatePromptContext: Identifiable {
        let id = UUID()
        let candidate: RemoteTrackCandidate
        let existingURL: URL
    }

    private var importContentTypes: [UTType] {
        var types: [UTType] = [.zip, .data]
        if let sflx = UTType(filenameExtension: "sflx") {
            types.insert(sflx, at: 0)
        }
        return types
    }

    private var supportedRegistryExtensions: [RegistryExtension] {
        store.registryExtensions.filter { $0.isSupportedOniOS }
    }

    private var unsupportedRegistryExtensions: [RegistryExtension] {
        store.registryExtensions.filter { !$0.isSupportedOniOS }
    }

    private var sortedSongs: [RemoteTrackCandidate] {
        switch uiState.selectedSort {
        case .songs:
            return uiState.searchResults
        case .albums:
            return uiState.searchResults.sorted {
                let cmp = $0.album.localizedCaseInsensitiveCompare($1.album)
                if cmp == .orderedSame {
                    return $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending
                }
                return cmp == .orderedAscending
            }
        case .year:
            return uiState.searchResults.sorted {
                let y0 = releaseYear(for: $0) ?? 0
                let y1 = releaseYear(for: $1) ?? 0
                if y0 != y1 {
                    return y0 > y1
                }
                return $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending
            }
        }
    }

    private var albumGroups: [AlbumGroup] {
        var buckets: [String: [RemoteTrackCandidate]] = [:]
        for item in uiState.searchResults {
            let albumName = item.album.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = albumName.isEmpty ? "Без альбома" : albumName
            buckets[key, default: []].append(item)
        }

        return buckets.map { key, items in
            let artist = items.first?.artist ?? "Неизвестный исполнитель"
            let year = items.compactMap { releaseYear(for: $0) }.first ?? extractedYear(from: key)
            return AlbumGroup(id: key, title: key, artist: artist, year: year, tracks: items)
        }
        .sorted {
            $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("Раздел", selection: $uiState.selectedTab) {
                    ForEach(SheetTab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 10)

                if let extID = runtime.pendingVerificationExtensionID {
                    verificationBanner(for: extID)
                }

                if let operation = runtime.activeOperationStatus {
                    HStack(spacing: 10) {
                        if let progress = runtime.activeDownloadProgress {
                            DownloadProgressRing(progress: progress, size: 22, lineWidth: 2.2, showPercentText: false)
                        } else {
                            ProgressView()
                                .controlSize(.small)
                        }
                        Text(operation)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        if runtime.queuedDownloadCount > 0 {
                            Text("В очереди: \(runtime.queuedDownloadCount)")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
                } else if let status = activeStatusBanner {
                    Text(status)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 8)
                }

                Divider()

                switch uiState.selectedTab {
                case .search:
                    searchSection
                case .installed:
                    installedSection
                case .registry:
                    registrySection
                }
            }
            .navigationTitle("Загрузки")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Закрыть") {
                        dismiss()
                    }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        showFileImporter = true
                    } label: {
                        Image(systemName: "doc.badge.plus")
                    }
                    .accessibilityLabel("Импорт .sflx")

                    Button {
                        showRegistrySettings = true
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                    }
                    .accessibilityLabel("Настройки реестра")
                }
            }
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: importContentTypes,
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls):
                    guard let url = urls.first else { return }
                    Task {
                        await store.importLocalArchive(from: url)
                    }
                case .failure(let error):
                    localAlertMessage = error.localizedDescription
                }
            }
            .sheet(isPresented: $showRegistrySettings) {
                registrySettingsSheet
            }
            .sheet(item: $editingSettingsExtension) { ext in
                extensionSettingsSheet(for: ext)
            }
            .sheet(item: $pendingDuplicate, onDismiss: {
                duplicateTimerTask?.cancel()
                duplicateTimerTask = nil
            }) { context in
                duplicateDecisionSheet(for: context)
            }
            .sheet(item: $qualityPromptCandidate, onDismiss: {
                selectedSourceExtensionID = nil
            }) { candidate in
                qualitySelectionSheet(for: candidate)
            }
            .sheet(item: $inspectedErrorInfo) { info in
                errorInspectorSheet(for: info)
            }
            .alert(
                "Загрузки",
                isPresented: Binding(
                    get: { localAlertMessage != nil },
                    set: { if !$0 { localAlertMessage = nil } }
                )
            ) {
                Button("ОК", role: .cancel) {}
            } message: {
                Text(localAlertMessage ?? "")
            }
            .onChange(of: runtime.previewError) { _, errorText in
                if let errorText, !errorText.isEmpty {
                    localAlertMessage = errorText
                }
            }
            .onDisappear {
                runtime.clearPreviewCache()
            }
            .task {
                if store.registryExtensions.isEmpty && !store.isLoadingRegistry {
                    await store.fetchRegistry()
                }
            }
        }
    }

    // MARK: - Quality Selection & Error Inspector Sheets

    private func qualitySelectionSheet(for candidate: RemoteTrackCandidate) -> some View {
        let errorInfo = runtime.failureInfo(for: candidate.id)
        let activeSourceID = selectedSourceExtensionID ?? candidate.allSources.first?.extensionID ?? candidate.extensionID

        return NavigationStack {
            List {
                Section {
                    Toggle("Автоперебор качества", isOn: $runtime.autoFallbackEnabled)

                    if let errorInfo {
                        Button {
                            runtime.clearDownloadError(for: candidate.id)
                            qualityPromptCandidate = nil
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                                inspectedErrorInfo = errorInfo
                            }
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "exclamationmark.circle.fill")
                                    .foregroundStyle(.red)
                                Text("Посмотреть ошибку")
                                    .foregroundStyle(.red)
                                    .fontWeight(.medium)
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                } footer: {
                    Text("Если выбранное качество недоступно или произойдёт сбой, приложение автоматически переберёт доступные варианты ниже по списку.")
                }

                if candidate.allSources.count > 1 {
                    Section("Источник загрузки") {
                        ForEach(candidate.allSources) { source in
                            let displayName = store.installedExtension(id: source.extensionID)?.displayName ?? source.extensionID
                            Button {
                                selectedSourceExtensionID = source.extensionID
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(displayName)
                                            .font(.body.weight(.medium))
                                            .foregroundStyle(.primary)
                                        HStack(spacing: 6) {
                                            Text(source.qualityBadge)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                            if source.hasLyrics {
                                                Text("• есть текст")
                                                    .font(.caption)
                                                    .foregroundStyle(.green)
                                            }
                                            if let p = source.previewURL, !p.isEmpty {
                                                Text("• превью")
                                                    .font(.caption)
                                                    .foregroundStyle(.secondary)
                                            }
                                        }
                                    }
                                    Spacer()
                                    if activeSourceID == source.extensionID {
                                        Image(systemName: "checkmark")
                                            .font(.body.weight(.semibold))
                                            .foregroundStyle(Color.accentColor)
                                    }
                                }
                            }
                        }
                    }
                }

                Section("Выберите качество") {
                    ForEach(DownloadQualityOption.allCases) { option in
                        Button {
                            runtime.selectedDownloadQuality = option
                            let fallback = runtime.autoFallbackEnabled
                            let chosenExtID = activeSourceID
                            qualityPromptCandidate = nil
                            enqueueSingle(
                                candidate,
                                replaceExistingURL: nil,
                                quality: option,
                                preferredExtensionID: chosenExtID,
                                allowFallback: fallback
                            )
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(option.shortTitle)
                                        .font(.body.weight(.medium))
                                        .foregroundStyle(.primary)
                                    Text(option.title)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if runtime.selectedDownloadQuality == option {
                                    Image(systemName: "checkmark")
                                        .font(.body.weight(.semibold))
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle(candidate.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") {
                        qualityPromptCandidate = nil
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func errorInspectorSheet(for info: DownloadFailureInfo) -> some View {
        NavigationStack {
            List {
                Section("Сторона ошибки") {
                    HStack(spacing: 10) {
                        Image(systemName: errorSideIcon(info.side))
                            .foregroundStyle(.red)
                        Text(info.side.rawValue)
                            .font(.body.weight(.semibold))
                    }
                }

                Section("Причина") {
                    Text(info.reason)
                        .font(.body)
                }

                Section("Параметры попытки") {
                    LabeledContent("Качество", value: info.qualityRequested.shortTitle)
                    LabeledContent("Автоперебор", value: info.autoFallbackUsed ? "Включён" : "Выключен")
                }

                if !info.technicalDetails.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Section("Технические детали") {
                        Text(info.technicalDetails)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Ошибка загрузки")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") {
                        inspectedErrorInfo = nil
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func errorSideIcon(_ side: DownloadFailureInfo.SourceSide) -> String {
        switch side {
        case .userDevice: return "wifi.exclamationmark"
        case .serverProvider: return "server.rack"
        case .qualityOrAccess: return "lock.slash"
        case .appProcessing: return "waveform.badge.exclamationmark"
        }
    }

    private func duplicateDecisionSheet(for context: DuplicatePromptContext) -> some View {
        NavigationStack {
            VStack(spacing: 16) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 40))
                    .foregroundStyle(.green)

                Text("Трек уже в библиотеке")
                    .font(.headline)

                Text("«\(context.candidate.title)» — \(context.candidate.artist)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 16)

                Text("Автоматически оставить оба через \(duplicateCountdown) сек.")
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(.secondary)

                HStack(spacing: 12) {
                    Button {
                        duplicateTimerTask?.cancel()
                        pendingDuplicate = nil
                        enqueueSingle(context.candidate, replaceExistingURL: context.existingURL)
                    } label: {
                        Text("Заменить")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .tint(.orange)

                    Button {
                        duplicateTimerTask?.cancel()
                        pendingDuplicate = nil
                        enqueueSingle(context.candidate, replaceExistingURL: nil)
                    } label: {
                        Text("Оставить оба")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding(.horizontal, 16)
                .padding(.top, 4)
            }
            .padding(.vertical, 20)
            .navigationTitle("Повторная загрузка")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") {
                        duplicateTimerTask?.cancel()
                        pendingDuplicate = nil
                    }
                }
            }
        }
        .presentationDetents([.height(270)])
        .presentationDragIndicator(.visible)
        .onAppear {
            startDuplicateCountdown(for: context)
        }
    }

    private func startDuplicateCountdown(for context: DuplicatePromptContext) {
        duplicateTimerTask?.cancel()
        duplicateCountdown = 10
        duplicateTimerTask = Task {
            for remaining in stride(from: 9, through: 0, by: -1) {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if Task.isCancelled { return }
                await MainActor.run {
                    duplicateCountdown = remaining
                }
            }
            if Task.isCancelled { return }
            await MainActor.run {
                if pendingDuplicate?.id == context.id {
                    pendingDuplicate = nil
                    enqueueSingle(context.candidate, replaceExistingURL: nil)
                }
            }
        }
    }

    private func verificationBanner(for extensionID: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark.shield")
                .foregroundStyle(.orange)
                .font(.body.weight(.semibold))

            Text("Требуется проверка для \(extensionID)")
                .font(.footnote.weight(.medium))
                .lineLimit(1)

            Spacer(minLength: 4)

            if isVerifying {
                ProgressView()
                    .controlSize(.small)
            } else {
                Button("Пройти") {
                    verifySession(for: extensionID)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .tint(.orange)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }

    private var activeStatusBanner: String? {
        if uiState.selectedTab == .search {
            return runtime.lastStatus ?? store.statusMessage
        }
        return store.statusMessage ?? runtime.lastStatus
    }

    private var sortBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(SearchSortMode.allCases) { mode in
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            uiState.selectedSort = mode
                        }
                    } label: {
                        Text(mode.rawValue)
                            .font(.caption.weight(uiState.selectedSort == mode ? .semibold : .regular))
                            .foregroundStyle(uiState.selectedSort == mode ? Color.black : Color.primary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(
                                Capsule()
                                    .fill(uiState.selectedSort == mode ? Color.white : Color.secondary.opacity(0.18))
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
        }
    }

    private var searchSection: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                TextField("Исполнитель или название трека", text: $uiState.searchQuery)
                    .textFieldStyle(.roundedBorder)
                    .submitLabel(.search)
                    .onSubmit {
                        runSearch()
                    }

                Button {
                    runSearch()
                } label: {
                    if runtime.isSearching {
                        ProgressView()
                            .frame(width: 22, height: 22)
                    } else {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 16, weight: .semibold))
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(runtime.isSearching || uiState.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || store.enabledDownloadExtensions.isEmpty)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            if !uiState.searchResults.isEmpty {
                sortBar
            }

            if store.enabledDownloadExtensions.isEmpty {
                ContentUnavailableView(
                    "Нет активных плагинов",
                    systemImage: "puzzlepiece.extension",
                    description: Text("Установите и включите плагин загрузки во вкладке «Реестр» или импортируйте локальный файл .sflx.")
                )
            } else if uiState.searchResults.isEmpty && !runtime.isSearching {
                ContentUnavailableView(
                    "Поиск треков",
                    systemImage: "arrow.down.circle",
                    description: Text("Активно плагинов загрузки: \(store.enabledDownloadExtensions.count).")
                )
            } else if uiState.selectedSort == .albums {
                List {
                    ForEach(albumGroups) { group in
                        Section {
                            ForEach(group.tracks) { candidate in
                                candidateRow(candidate)
                            }
                        } header: {
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(group.title)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                        .textCase(nil)
                                    Text(group.year != nil ? "\(group.artist) • \(group.year!) • \(group.tracks.count) трек." : "\(group.artist) • \(group.tracks.count) трек.")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .textCase(nil)
                                }
                                Spacer()
                                Button {
                                    enqueueAlbum(group.tracks)
                                } label: {
                                    Label("Скачать альбом", systemImage: "arrow.down.circle.fill")
                                        .font(.caption.weight(.semibold))
                                        .textCase(nil)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                    }
                }
                .listStyle(.insetGrouped)
            } else {
                List(sortedSongs) { candidate in
                    candidateRow(candidate)
                }
                .listStyle(.plain)
            }
        }
    }

    private func candidateRow(_ candidate: RemoteTrackCandidate) -> some View {
        let isDownloading = runtime.downloadingCandidateIDs.contains(candidate.id)
        let isActiveDownload = runtime.activeDownloadCandidateID == candidate.id
        let isQueued = runtime.isQueued(candidateID: candidate.id)
        let hasFailure = runtime.failureInfo(for: candidate.id) != nil
        let hasLyrics = runtime.hasLyrics(for: candidate.id)
        let isThisPreview = runtime.previewCandidateID == candidate.id
        let isThisPreviewLoading = isThisPreview && runtime.isPreviewLoading
        let isThisPreviewPlaying = isThisPreview && runtime.isPreviewPlaying
        let existingURL = findExistingLibraryURL(for: candidate)
        let effectivePreview = candidate.effectivePreviewURL?.trimmingCharacters(in: .whitespacesAndNewlines)

        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(candidate.title)
                    .font(.body.weight(.medium))
                    .lineLimit(1)

                Text(subtitle(for: candidate))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                HStack(spacing: 6) {
                    Text(candidate.qualityBadge)
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.secondary.opacity(0.18), in: Capsule())

                    if hasLyrics {
                        Text("Т")
                            .font(.caption2.weight(.semibold))
                            .frame(width: 17, height: 17)
                            .background(Color.secondary.opacity(0.18), in: Circle())
                            .accessibilityLabel("Есть текст песни")
                    }

                    if candidate.allSources.count > 1 {
                        Text(candidate.allSources.map(\.extensionID).joined(separator: " • "))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else {
                        Text(candidate.extensionID)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }

                    if candidate.duration > 0 {
                        Text(formatDuration(candidate.duration))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Spacer(minLength: 8)

            if let effectivePreview, !effectivePreview.isEmpty {
                Button {
                    runtime.togglePreview(for: candidate, store: store)
                } label: {
                    ZStack {
                        if isThisPreviewLoading {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: isThisPreviewPlaying ? "pause.circle.fill" : "play.circle")
                                .font(.system(size: 25))
                                .foregroundStyle(isThisPreviewPlaying ? Color.pink : Color.secondary)
                        }
                    }
                    .frame(width: 28, height: 28)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isThisPreviewPlaying ? "Остановить превью \(candidate.title)" : "Предпрослушать \(candidate.title)")
            }

            if isActiveDownload, let progress = runtime.activeDownloadProgress {
                CancelHoldDownloadButton(size: 34, onCancel: {
                    runtime.cancelDownload(for: candidate.id)
                }) {
                    DownloadProgressRing(progress: progress, size: 34, lineWidth: 2.8, showPercentText: true)
                }
                .accessibilityLabel("Загрузка \(candidate.title). Удерживайте 3 секунды для отмены")
            } else if isDownloading || isQueued {
                CancelHoldDownloadButton(size: 30, onCancel: {
                    runtime.cancelDownload(for: candidate.id)
                }) {
                    Image(systemName: "clock.circle")
                        .font(.system(size: 24))
                        .foregroundStyle(.secondary)
                }
                .accessibilityLabel("В очереди \(candidate.title). Удерживайте 3 секунды для отмены")
            } else if hasFailure {
                Button {
                    selectedSourceExtensionID = candidate.allSources.first?.extensionID ?? candidate.extensionID
                    qualityPromptCandidate = candidate
                } label: {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.system(size: 26))
                        .foregroundStyle(.red)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Ошибка загрузки \(candidate.title). Нажмите для выбора качества или просмотра ошибки")
            } else if let existingURL {
                Button {
                    pendingDuplicate = DuplicatePromptContext(candidate: candidate, existingURL: existingURL)
                } label: {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 26))
                        .foregroundStyle(.green)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Уже в библиотеке, скачать повторно \(candidate.title)")
            } else {
                Button {
                    selectedSourceExtensionID = candidate.allSources.first?.extensionID ?? candidate.extensionID
                    qualityPromptCandidate = candidate
                } label: {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.system(size: 26))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Выбрать качество и скачать \(candidate.title)")
            }
        }
        .padding(.vertical, 2)
    }

    private var installedSection: some View {
        Group {
            if store.installedExtensions.isEmpty {
                ContentUnavailableView(
                    "Плагины не установлены",
                    systemImage: "shippingbox",
                    description: Text("Откройте «Реестр» или нажмите иконку файла в правом верхнем углу для импорта .sflx.")
                )
            } else {
                List {
                    ForEach(store.installedExtensions) { ext in
                        let hasEndpoint = !runtime.customEndpoint(for: ext.id).isEmpty
                        HStack(alignment: .center, spacing: 12) {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(ext.displayName)
                                        .font(.body.weight(.medium))
                                    Text("v\(ext.version)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }

                                Text(ext.description)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)

                                HStack(spacing: 8) {
                                    Text(ext.category)
                                        .font(.caption2.weight(.semibold))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.secondary.opacity(0.18), in: Capsule())

                                    if hasEndpoint {
                                        Text("customEndpoint")
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(.green)
                                    }

                                    if ext.entryFileName == nil {
                                        Text("JS-файл не найден")
                                            .font(.caption2)
                                            .foregroundStyle(.orange)
                                    }
                                }
                            }

                            Spacer(minLength: 8)

                            Button {
                                draftEndpoint = runtime.customEndpoint(for: ext.id)
                                draftApiKey = runtime.customEndpointApiKey(for: ext.id)
                                editingSettingsExtension = ext
                            } label: {
                                Image(systemName: hasEndpoint ? "gearshape.fill" : "gearshape")
                                    .foregroundStyle(hasEndpoint ? Color.accentColor : Color.secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Настройки \(ext.displayName)")

                            Toggle(
                                "",
                                isOn: Binding(
                                    get: { ext.isEnabled },
                                    set: { store.setEnabled($0, for: ext) }
                                )
                            )
                            .labelsHidden()
                        }
                        .padding(.vertical, 2)
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button(role: .destructive) {
                                store.deleteExtension(ext)
                            } label: {
                                Label("Удалить", systemImage: "trash")
                            }
                        }
                    }
                }
                .listStyle(.plain)
            }
        }
    }

    private func extensionSettingsSheet(for ext: InstalledExtension) -> some View {
        NavigationStack {
            Form {
                Section {
                    TextField("http://192.168.1.10:8000", text: $draftEndpoint)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("Custom endpoint (URL)")
                } footer: {
                    Text("Базовый URL своего совместимого сервера (например, qobuz-rest-api). Используется до основного API и обходит api.zarz.moe.")
                }

                Section {
                    SecureField("Необязательно", text: $draftApiKey)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("Custom endpoint API key")
                } footer: {
                    Text("Если задан, отправляется в заголовке X-API-Key.")
                }

                if runtime.signedSessionConfig(for: ext.id) != nil {
                    Section("Сессия") {
                        Button("Пройти проверку") {
                            editingSettingsExtension = nil
                            verifySession(for: ext.id)
                        }
                        .disabled(isVerifying)

                        Button(role: .destructive) {
                            Task {
                                await runtime.clearSignedSession(for: ext.id)
                                runtime.lastStatus = "Сессия \(ext.displayName) сброшена."
                            }
                        } label: {
                            Text("Сбросить сессию")
                        }
                    }
                }

                Section {
                    Button(role: .destructive) {
                        draftEndpoint = ""
                        draftApiKey = ""
                        runtime.setCustomEndpoint("", for: ext.id)
                        runtime.setCustomEndpointApiKey("", for: ext.id)
                        editingSettingsExtension = nil
                    } label: {
                        Text("Очистить настройки")
                    }
                }
            }
            .navigationTitle(ext.displayName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Отмена") {
                        editingSettingsExtension = nil
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Сохранить") {
                        runtime.setCustomEndpoint(draftEndpoint, for: ext.id)
                        runtime.setCustomEndpointApiKey(draftApiKey, for: ext.id)
                        editingSettingsExtension = nil
                    }
                    .fontWeight(.semibold)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private var registrySection: some View {
        VStack(spacing: 0) {
            HStack {
                if let updated = store.registryUpdatedAt {
                    Text("Обновлено: \(updated.prefix(10))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    Task {
                        await store.fetchRegistry()
                    }
                } label: {
                    if store.isLoadingRegistry {
                        ProgressView()
                    } else {
                        Label("Обновить", systemImage: "arrow.clockwise")
                            .font(.caption.weight(.medium))
                    }
                }
                .disabled(store.isLoadingRegistry)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)

            if store.registryExtensions.isEmpty && !store.isLoadingRegistry {
                ContentUnavailableView(
                    "Реестр пуст",
                    systemImage: "tray",
                    description: Text("Нажмите «Обновить», чтобы загрузить список плагинов из registry.json.")
                )
            } else {
                List {
                    if !supportedRegistryExtensions.isEmpty {
                        Section("Доступные для iOS") {
                            ForEach(supportedRegistryExtensions) { item in
                                registryRow(item)
                            }
                        }
                    }

                    if !unsupportedRegistryExtensions.isEmpty {
                        Section("Не поддерживаются на iOS (Python)") {
                            ForEach(unsupportedRegistryExtensions) { item in
                                registryRow(item)
                            }
                        }
                    }
                }
                .listStyle(.insetGrouped)
            }
        }
    }

    @ViewBuilder
    private func registryRow(_ item: RegistryExtension) -> some View {
        let installed = store.isInstalled(item.id)
        let isInstalling = store.installingIDs.contains(item.id)

        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(item.displayName)
                        .font(.body.weight(.medium))
                    Text("v\(item.version)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Text(item.description)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)

                HStack(spacing: 6) {
                    Text(item.category)
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.secondary.opacity(0.18), in: Capsule())

                    if item.isPythonRuntime {
                        Text("python")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.orange)
                    }
                }
            }

            Spacer(minLength: 8)

            if !item.isSupportedOniOS {
                Image(systemName: "slash.circle")
                    .foregroundStyle(.secondary)
            } else if isInstalling {
                ProgressView()
            } else if installed {
                Button("Обновить") {
                    Task {
                        await store.installFromRegistry(item)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            } else {
                Button("Скачать") {
                    Task {
                        await store.installFromRegistry(item)
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
        .padding(.vertical, 2)
    }

    private var registrySettingsSheet: some View {
        NavigationStack {
            Form {
                Section("URL реестра (registry.json)") {
                    TextField("https://.../registry.json", text: $store.registryURLString)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    Button("Сбросить на Mornye по умолчанию") {
                        store.registryURLString = ExtensionStore.defaultRegistryURLString
                    }
                }

                Section {
                    Button("Импортировать локальный .sflx") {
                        showRegistrySettings = false
                        showFileImporter = true
                    }
                    Button("Обновить реестр") {
                        showRegistrySettings = false
                        Task {
                            await store.fetchRegistry()
                        }
                    }
                }

                Section("Подробный лог (запросы, ответы, JS)") {
                    HStack {
                        Text("Записей в памяти")
                        Spacer()
                        Text("\(runtime.debugLogEntries.count)")
                            .foregroundStyle(.secondary)
                    }

                    Button {
                        do {
                            let savedURL = try runtime.saveDebugLogToFile()
                            localAlertMessage = "Лог сохранён: Documents/Logs/\(savedURL.lastPathComponent)"
                        } catch {
                            localAlertMessage = "Не удалось сохранить лог: \(error.localizedDescription)"
                        }
                    } label: {
                        Label("Сохранить лог в файл", systemImage: "square.and.arrow.down")
                    }

                    if let savedURL = runtime.lastSavedLogURL {
                        ShareLink(item: savedURL) {
                            Label("Поделиться: \(savedURL.lastPathComponent)", systemImage: "square.and.arrow.up")
                        }
                    }

                    Button {
                        UIPasteboard.general.string = runtime.debugLogText()
                        localAlertMessage = "Лог скопирован в буфер обмена."
                    } label: {
                        Label("Копировать лог", systemImage: "doc.on.doc")
                    }
                    .disabled(runtime.debugLogEntries.isEmpty)

                    Button(role: .destructive) {
                        runtime.clearDebugLog()
                    } label: {
                        Label("Очистить лог", systemImage: "trash")
                    }
                    .disabled(runtime.debugLogEntries.isEmpty)

                    if runtime.debugLogEntries.isEmpty {
                        Text("Журнал пока пуст. Выполните поиск или загрузку трека.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ScrollView([.vertical, .horizontal]) {
                            Text(runtime.debugLogText())
                                .font(.system(size: 11, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(8)
                        }
                        .frame(minHeight: 180, maxHeight: 320)
                        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                    }
                }
            }
            .navigationTitle("Настройки реестра")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Готово") {
                        showRegistrySettings = false
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func runSearch() {
        let query = uiState.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }

        Task {
            uiState.searchResults = await runtime.search(
                query: query,
                using: store.enabledDownloadExtensions,
                store: store
            )
        }
    }

    private func enqueueSingle(
        _ candidate: RemoteTrackCandidate,
        replaceExistingURL: URL?,
        quality: DownloadQualityOption? = nil,
        preferredExtensionID: String? = nil,
        allowFallback: Bool? = nil,
        allowAutoVerify: Bool = true
    ) {
        runtime.enqueueDownloads(
            [candidate],
            to: tracksDirectory,
            store: store,
            quality: quality,
            preferredExtensionID: preferredExtensionID,
            allowFallback: allowFallback,
            replaceExistingURL: replaceExistingURL
        ) { result in
            switch result {
            case .success(let savedURL):
                Task {
                    await onTrackDownloaded(savedURL)
                }
            case .failure(SignedSessionError.verificationRequired):
                if allowAutoVerify {
                    let targetExtID = preferredExtensionID ?? candidate.extensionID
                    verifySession(for: targetExtID) {
                        enqueueSingle(
                            candidate,
                            replaceExistingURL: replaceExistingURL,
                            quality: quality,
                            preferredExtensionID: preferredExtensionID,
                            allowFallback: allowFallback,
                            allowAutoVerify: false
                        )
                    }
                } else {
                    let targetExtID = preferredExtensionID ?? candidate.extensionID
                    runtime.lastStatus = "Требуется повторная проверка для \(targetExtID)."
                }
            case .failure(is CancellationError):
                break
            case .failure:
                break
            }
        }
    }

    private func enqueueAlbum(_ candidates: [RemoteTrackCandidate]) {
        guard !candidates.isEmpty else { return }
        runtime.enqueueDownloads(
            candidates,
            to: tracksDirectory,
            store: store,
            quality: runtime.selectedDownloadQuality,
            preferredExtensionID: nil,
            allowFallback: runtime.autoFallbackEnabled
        ) { result in
            switch result {
            case .success(let savedURL):
                Task {
                    await onTrackDownloaded(savedURL)
                }
            case .failure(is CancellationError):
                break
            case .failure:
                break
            }
        }
    }

    private func verifySession(for extensionID: String, onSuccess: (() -> Void)? = nil) {
        guard !isVerifying else { return }
        isVerifying = true
        Task {
            defer { isVerifying = false }
            do {
                try await runtime.startVerification(for: extensionID)
                runtime.lastStatus = "Проверка для \(extensionID) пройдена."
                onSuccess?()
            } catch {
                let nsError = error as NSError
                let isUserCancel = nsError.domain == "com.apple.AuthenticationServices.WebAuthenticationSession" && nsError.code == 1
                if isUserCancel {
                    runtime.lastStatus = "Проверка отменена."
                } else {
                    localAlertMessage = error.localizedDescription
                }
            }
        }
    }

    private func findExistingLibraryURL(for candidate: RemoteTrackCandidate) -> URL? {
        let targetTitle = normalize(candidate.title)
        let targetArtist = normalize(candidate.artist)
        let expectedFileName = normalize("\(candidate.artist) - \(candidate.title)")

        if let match = library.tracks.first(where: { track in
            let titleMatch = normalize(track.title) == targetTitle
            let artistMatch = normalize(track.artist) == targetArtist
            let fileMatch = normalize((track.fileName as NSString).deletingPathExtension) == expectedFileName
            return (titleMatch && artistMatch) || fileMatch
        }) {
            return library.fileURL(for: match)
        }
        return nil
    }

    private func normalize(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private func releaseYear(for candidate: RemoteTrackCandidate) -> Int? {
        if let date = candidate.releaseDate, let year = extractedYear(from: date) {
            return year
        }
        return extractedYear(from: candidate.album)
    }

    private func extractedYear(from text: String) -> Int? {
        guard let regex = try? NSRegularExpression(pattern: "\\b(19|20)\\d{2}\\b"),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range, in: text) else {
            return nil
        }
        return Int(text[range])
    }

    private func subtitle(for candidate: RemoteTrackCandidate) -> String {
        if candidate.album.isEmpty {
            return candidate.artist
        }
        return "\(candidate.artist) — \(candidate.album)"
    }

    private func formatDuration(_ seconds: TimeInterval) -> String {
        let total = Int(seconds)
        let mins = total / 60
        let secs = total % 60
        return String(format: "%d:%02d", mins, secs)
    }
}

struct DownloadProgressRing: View {
    let progress: Double
    var size: CGFloat = 34
    var lineWidth: CGFloat = 2.8
    var showPercentText: Bool = true
    var tint: Color = .accentColor

    private var clamped: Double {
        max(0.0, min(1.0, progress))
    }

    var body: some View {
        ZStack {
            Circle()
                .stroke(Color.secondary.opacity(0.25), lineWidth: lineWidth)
            Circle()
                .trim(from: 0, to: clamped)
                .stroke(tint, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
            if showPercentText {
                Text("\(Int((clamped * 100).rounded()))%")
                    .font(.system(size: max(8, size * 0.27), weight: .semibold).monospacedDigit())
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
            }
        }
        .frame(width: size, height: size)
        .animation(.easeOut(duration: 0.15), value: clamped)
    }
}

private struct CancelHoldDownloadButton<Content: View>: View {
    let size: CGFloat
    let holdDuration: TimeInterval = 3.0
    let onCancel: () -> Void
    @ViewBuilder let content: () -> Content

    @State private var isPressing = false
    @State private var cancelProgress: CGFloat = 0
    @State private var holdTask: Task<Void, Never>?

    var body: some View {
        ZStack {
            content()

            if isPressing || cancelProgress > 0 {
                Circle()
                    .trim(from: 0, to: cancelProgress)
                    .stroke(Color.red, style: StrokeStyle(lineWidth: 3.0, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .frame(width: size + 6, height: size + 6)
            }
        }
        .frame(width: size + 6, height: size + 6)
        .contentShape(Circle())
        .onLongPressGesture(minimumDuration: holdDuration, maximumDistance: 30, pressing: { pressing in
            if pressing {
                startHold()
            } else {
                cancelHold()
            }
        }, perform: {
            triggerCancel()
        })
        .onDisappear {
            holdTask?.cancel()
            holdTask = nil
        }
    }

    private func startHold() {
        holdTask?.cancel()
        isPressing = true
        cancelProgress = 0
        withAnimation(.linear(duration: holdDuration)) {
            cancelProgress = 1.0
        }
        holdTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(holdDuration * 1_000_000_000))
            if Task.isCancelled { return }
            await MainActor.run {
                if isPressing {
                    triggerCancel()
                }
            }
        }
    }

    private func cancelHold() {
        holdTask?.cancel()
        holdTask = nil
        isPressing = false
        withAnimation(.easeOut(duration: 0.18)) {
            cancelProgress = 0
        }
    }

    private func triggerCancel() {
        holdTask?.cancel()
        holdTask = nil
        isPressing = false
        cancelProgress = 0
        let generator = UIImpactFeedbackGenerator(style: .medium)
        generator.impactOccurred()
        onCancel()
    }
}
